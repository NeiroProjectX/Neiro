import SwiftUI

/// 播放队列：多音轨支持卡外删除与拖柄排序；外源单条长拼接音轨自动切入章节目录视图。
struct QueueView: View {
    private let player = AudioPlayerService.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.asmrAPI) private var api
    @Environment(ExternalSourceRegistry.self) private var externalSources: ExternalSourceRegistry?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isEditing = false
    @State private var rowFrames: [String: CGRect] = [:]
    @State private var draggingOriginEntryID: String?
    @State private var draggingEntryID: String?
    @State private var dragStartIndex: Int = 0
    @State private var dragRowStride: CGFloat = 56
    @State private var currentDragTranslationY: CGFloat = 0
    @State private var lastSwapTimestamp: TimeInterval = 0
    @State private var didScrollToCurrentOnAppear = false
    @GestureState private var isReorderGestureActive = false

    private static let reorderCoordinateSpace = "neiro.queue.reorderArea"

    private var chapterContext: QueueChapterContext? {
        let _ = player.workMetadataRevision
        guard player.queue.count == 1,
              let track = player.queue.first,
              let workID = track.workId,
              let work = player.cachedWork(for: workID),
              work.sourceMount != nil,
              let chapters = work.externalMetadata?.audioChapters,
              !chapters.isEmpty,
              SourceAudioChapterPlayback.targetTrack(for: work, tracks: [track]) != nil else {
            return nil
        }
        return QueueChapterContext(work: work, track: track, chapters: chapters)
    }

    var body: some View {
        let activeChapters = chapterContext
        Group {
            if player.queue.isEmpty {
                EmptyStateView(
                    title: "播放队列为空",
                    systemImage: "list.bullet",
                    message: "从作品详情页添加音频到队列"
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.top, 54)
            } else if let activeChapters {
                chapterQueueScroll(activeChapters)
            } else {
                queueList
            }
        }
        .background(NeiroTheme.background, ignoresSafeAreaEdges: .bottom)
        .neiroSheetHeader(
            title: NeiroLocalization.string("播放队列"),
            leading: {
                if !player.queue.isEmpty && activeChapters == nil {
                    Button(NeiroLocalization.string(isEditing ? "完成" : "编辑")) {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            isEditing.toggle()
                        }
                        resetDragState()
                    }
                    .buttonStyle(NeiroTextActionStyle())
                }
            },
            trailing: {
                if !isEditing || activeChapters != nil {
                    Button("完成") { dismiss() }
                        .buttonStyle(NeiroTextActionStyle())
                }
            }
        )
        .neiroSheetSurface()
        .task {
            if player.queue.count <= 1, let track = player.currentTrack {
                if track.isFromDirectoryTree || track.mediaRoute.isExternal || track.mediaRoute.isSelfHosted {
                    await ExternalLibraryPlaybackHelper.hydrateDirectoryQueueIfNeeded(
                        for: track,
                        api: api,
                        registry: externalSources
                    )
                }
                if player.queue.count <= 1, track.workId != nil {
                    await player.hydrateQueueUsingTrackSelectionPolicy(api: api)
                }
            }
        }
        .onChange(of: isReorderGestureActive) { _, isActive in
            if !isActive { resetDragState() }
        }
        .onChange(of: player.queue.isEmpty) { _, isEmpty in
            if isEmpty {
                isEditing = false
                resetDragState()
            }
        }
        .onChange(of: activeChapters != nil) { _, isChapterMode in
            if isChapterMode {
                isEditing = false
                resetDragState()
            }
        }
        .onDisappear { resetDragState() }
    }

    // MARK: - 外源长音轨章节队列

    private func chapterQueueScroll(_ context: QueueChapterContext) -> some View {
        let activeIndex = SourceAudioChapterPlayback.activeIndex(
            for: context.work,
            target: context.track,
            current: player.currentTrack,
            position: player.position
        )
        let totalSeconds = resolvedChapterTotalDuration(for: context)
        let currentPosition = resolvedChapterPosition(for: context)

        return ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                chapterSummaryCard(
                    context: context,
                    totalSeconds: totalSeconds,
                    activeIndex: activeIndex
                )

                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .firstTextBaseline) {
                        Text("章节目录")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(NeiroTheme.textSecondary)
                        Spacer(minLength: 8)
                        Text(String(format: NeiroLocalization.string("当前 %@"), formatChapterTimestamp(currentPosition)))
                            .font(.system(size: 12, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(NeiroTheme.textTertiary)
                    }
                    .padding(.horizontal, 4)

                    VStack(spacing: 8) {
                        ForEach(Array(context.chapters.enumerated()), id: \.offset) { index, chapter in
                            chapterCard(
                                chapter,
                                index: index,
                                in: context,
                                totalSeconds: totalSeconds,
                                isCurrent: activeIndex == index
                            )
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, NeiroLayout.pageBottomSpacing)
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize)
        .background(NeiroTheme.background, ignoresSafeAreaEdges: .bottom)
    }

    private func chapterSummaryCard(
        context: QueueChapterContext,
        totalSeconds: Double?,
        activeIndex: Int?
    ) -> some View {
        let coverURL = context.work.sourceMount?.coverURL ?? context.track.artworkUrl.flatMap(URL.init(string:))
        return VStack(alignment: .leading, spacing: 6) {
            Text(context.work.displayId)
                .font(.system(size: 16, weight: .bold, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(NeiroTheme.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)

            HStack(spacing: 5) {
                if let totalSeconds, totalSeconds > 0 {
                    Text(formatChapterTimestamp(totalSeconds))
                        .font(.system(size: 12.5, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(NeiroTheme.textSecondary)
                    Text("·")
                        .font(.caption)
                        .foregroundStyle(NeiroTheme.textTertiary)
                }
                Text(String(format: NeiroLocalization.string("%lld 章节"), Int64(context.chapters.count)))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(NeiroTheme.textSecondary)
                if let activeIndex {
                    Text("·")
                        .font(.caption)
                        .foregroundStyle(NeiroTheme.textTertiary)
                    Text(String(format: NeiroLocalization.string("当前第 %lld 章"), Int64(activeIndex + 1)))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(NeiroTheme.accentText)
                }
            }
            .lineLimit(1)
        }
        .padding(.leading, 72)
        .padding(.trailing, 14)
        .padding(.vertical, 13)
        .frame(maxWidth: .infinity, minHeight: 74, alignment: .leading)
        .background {
            NeiroInsetGradientArtworkLayer(
                url: coverURL,
                targetPointSize: CGSize(width: 240, height: 180),
                inset: 7,
                cornerRadius: 6,
                maxArtworkWidth: 96,
                widthRatio: 0.44
            )
            .environment(\.sourceRequestContext, context.track.liveImageRequestContext)
        }
        .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        .neiroCardSurface(cornerRadius: 13)
    }

    private func chapterCard(
        _ chapter: ExternalAudioChapter,
        index: Int,
        in context: QueueChapterContext,
        totalSeconds: Double?,
        isCurrent: Bool
    ) -> some View {
        let nextStart = index + 1 < context.chapters.count ? context.chapters[index + 1].startTime : nil
        let resolvedEnd = nextStart ?? totalSeconds
        let chapterDuration = resolvedEnd.map { max(0, $0 - chapter.startTime) }

        return Button {
            _ = SourceAudioChapterPlayback.select(
                chapter,
                work: context.work,
                tracks: [context.track],
                player: player
            )
        } label: {
            HStack(spacing: 10) {
                Group {
                    if isCurrent {
                        QueueAnimatedWaveform(
                            isPlaying: player.isPlaying && !reduceMotion,
                            color: NeiroTheme.accentText
                        )
                    } else {
                        Text(String(format: "%02d", index + 1))
                            .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(NeiroTheme.textTertiary)
                    }
                }
                .frame(width: 24, alignment: .center)

                VStack(alignment: .leading, spacing: 3) {
                    Text(chapter.title)
                        .font(.subheadline.weight(isCurrent ? .bold : .medium))
                        .foregroundStyle(isCurrent ? NeiroTheme.accentText : NeiroTheme.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Text(chapterRangeText(start: chapter.startTime, end: resolvedEnd))
                        .font(.system(size: 11.5, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(isCurrent ? NeiroTheme.textSecondary : NeiroTheme.textTertiary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if let chapterDuration, chapterDuration > 0 {
                    Text(formatDuration(chapterDuration))
                        .font(.system(size: 12, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(isCurrent ? NeiroTheme.textSecondary : NeiroTheme.textTertiary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(NeiroTheme.surface, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(
                        isCurrent ? NeiroTheme.accentCrimson : NeiroTheme.hairline,
                        lineWidth: isCurrent ? 1.75 : 0.5
                    )
                    .allowsHitTesting(false)
            }
            .shadow(
                color: .black.opacity(colorScheme == .light ? 0.04 : 0),
                radius: 5,
                y: 2
            )
            .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }

    // MARK: - 多音轨播放队列（卡外编辑与拖柄排序）

    private var queueEntries: [QueueEntry] {
        var counts: [String: Int] = [:]
        return player.queue.enumerated().map { index, track in
            let occurrence = counts[track.id, default: 0]
            counts[track.id] = occurrence + 1
            return QueueEntry(id: "\(track.id)#\(occurrence)", index: index, track: track)
        }
    }

    private var queueList: some View {
        let entries = queueEntries
        return ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 8) {
                    ForEach(entries) { entry in
                        reorderableRow(entry, in: entries)
                            .id(entry.id)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, NeiroLayout.pageBottomSpacing)
                .coordinateSpace(name: Self.reorderCoordinateSpace)
                .onPreferenceChange(QueueRowFramePreferenceKey.self) { frames in
                    rowFrames.merge(frames) { _, new in new }
                }
            }
            .scrollIndicators(.hidden)
            .scrollBounceBehavior(.basedOnSize)
            .scrollDisabled(draggingEntryID != nil)
            .background(NeiroTheme.background, ignoresSafeAreaEdges: .bottom)
            .onAppear {
                scrollToCurrentEntryIfNeeded(entries: entries, proxy: proxy)
            }
            .onChange(of: entries.count) { _, _ in
                scrollToCurrentEntryIfNeeded(entries: entries, proxy: proxy)
            }
        }
    }

    private func scrollToCurrentEntryIfNeeded(entries: [QueueEntry], proxy: ScrollViewProxy) {
        guard !didScrollToCurrentOnAppear,
              entries.count > 1,
              entries.indices.contains(player.currentIndex) else { return }
        didScrollToCurrentOnAppear = true
        let targetID = entries[player.currentIndex].id
        DispatchQueue.main.async {
            proxy.scrollTo(targetID, anchor: .center)
        }
    }

    private func reorderableRow(_ entry: QueueEntry, in entries: [QueueEntry]) -> some View {
        let isCurrent = entry.index == player.currentIndex
        let isDragging = draggingEntryID == entry.id
        let canReorder = entries.count > 1
        let shiftedSlots = isDragging ? (entry.index - dragStartIndex) : 0
        let visualOffsetY = isDragging ? (currentDragTranslationY - CGFloat(shiftedSlots) * dragRowStride) : 0

        return HStack(spacing: 10) {
            if isEditing {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        player.removeFromQueue(at: entry.index)
                    }
                } label: {
                    Image(systemName: "minus.circle.fill")
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, NeiroTheme.destructiveAccent)
                        .font(.system(size: 20))
                        .frame(width: 26, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(NeiroLocalization.string("移除"))
                .transition(.move(edge: .leading).combined(with: .opacity))
            }

            queueCard(entry, isCurrent: isCurrent, isDragging: isDragging)

            if isEditing && canReorder {
                Image(systemName: "line.3.horizontal")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(isDragging ? NeiroTheme.accentText : NeiroTheme.textTertiary)
                    .frame(width: 26, height: 36)
                    .contentShape(Rectangle())
                    .highPriorityGesture(handleDragGesture(for: entry.id))
                    .accessibilityLabel(NeiroLocalization.string("拖动调整顺序"))
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .background {
            GeometryReader { proxy in
                Color.clear.preference(
                    key: QueueRowFramePreferenceKey.self,
                    value: [entry.id: proxy.frame(in: .named(Self.reorderCoordinateSpace))]
                )
            }
        }
        .scaleEffect(isDragging ? 1.022 : 1.0)
        .shadow(
            color: isDragging ? Color.black.opacity(colorScheme == .dark ? 0.34 : 0.16) : .clear,
            radius: isDragging ? 10 : 0,
            x: 0,
            y: isDragging ? 5 : 0
        )
        .offset(y: visualOffsetY)
        .zIndex(isDragging ? 100 : 0)
        .animation(.spring(response: 0.24, dampingFraction: 0.86), value: entries.map(\.id))
        .animation(.easeOut(duration: 0.16), value: isDragging)
        // 使用 ScrollView 同级长按识别器，确保直接滑动曲目卡片可流畅滚动并触发半屏到大屏切换。
        .scrollSafeLongPressReorder(
            isEnabled: canReorder,
            minimumPressDuration: 0.24,
            onDragBegan: {
                beginDragIfNeeded(for: entry.id)
            },
            onDragChanged: { translationY in
                updateDragTranslation(translationY, for: entry.id)
            },
            onDragEnded: {
                resetDragState()
            }
        )
    }

    private func queueCard(_ entry: QueueEntry, isCurrent: Bool, isDragging: Bool) -> some View {
        let borderColor: Color = (isDragging || isCurrent) ? NeiroTheme.accentCrimson : NeiroTheme.hairline
        let borderWidth: CGFloat = (isDragging || isCurrent) ? 1.75 : 0.5

        return HStack(spacing: 10) {
            Group {
                if isCurrent {
                    QueueAnimatedWaveform(
                        isPlaying: player.isPlaying && !reduceMotion,
                        color: NeiroTheme.accentText
                    )
                } else {
                    Text(String(format: "%02d", entry.index + 1))
                        .font(.system(size: 12.5, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(NeiroTheme.textTertiary)
                }
            }
            .frame(width: 24, alignment: .center)

            Text(TrackTitleFormatter.displayTitle(from: entry.track.title))
                .font(.subheadline.weight(isCurrent ? .bold : .medium))
                .foregroundStyle(isCurrent ? NeiroTheme.accentText : NeiroTheme.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)

            if let duration = entry.track.duration, duration > 0 {
                Text(formatDuration(duration))
                    .font(.system(size: 12.5, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(isCurrent ? NeiroTheme.textSecondary : NeiroTheme.textTertiary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 48)
        .frame(maxWidth: .infinity)
        .background(NeiroTheme.surface, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(borderColor, lineWidth: borderWidth)
                .allowsHitTesting(false)
        }
        .shadow(
            color: .black.opacity(colorScheme == .light ? 0.04 : 0),
            radius: 5,
            y: 2
        )
        .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        .onTapGesture {
            guard !isEditing, draggingEntryID == nil else { return }
            player.play(at: entry.index)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }

    // MARK: - 拖拽换位手势

    private func handleDragGesture(for entryID: String) -> some Gesture {
        DragGesture(minimumDistance: 2, coordinateSpace: .named(Self.reorderCoordinateSpace))
            .updating($isReorderGestureActive) { _, active, _ in
                active = true
            }
            .onChanged { dragValue in
                beginDragIfNeeded(for: entryID)
                updateDragTranslation(dragValue.translation.height, for: entryID)
            }
            .onEnded { _ in
                resetDragState()
            }
    }

    private func beginDragIfNeeded(for entryID: String) {
        guard draggingOriginEntryID != entryID else { return }
        let entries = queueEntries
        guard entries.count > 1,
              let startIdx = entries.firstIndex(where: { $0.id == entryID }) else { return }
        draggingOriginEntryID = entryID
        draggingEntryID = entryID
        dragStartIndex = startIdx
        let rowHeight = rowFrames[entryID]?.height ?? 48
        dragRowStride = rowHeight + 8
        currentDragTranslationY = 0
        NeiroHaptics.impact(.medium)
    }

    private func updateDragTranslation(_ translationY: CGFloat, for entryID: String) {
        guard draggingOriginEntryID == entryID,
              let activeEntryID = draggingEntryID else { return }
        currentDragTranslationY = translationY
        let entries = queueEntries
        guard let currentIndex = entries.firstIndex(where: { $0.id == activeEntryID }) else { return }

        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastSwapTimestamp >= 0.08 else { return }

        let desiredOffsetSlots = Int((translationY / max(dragRowStride, 40)).rounded())
        let targetIndex = min(max(0, dragStartIndex + desiredOffsetSlots), entries.count - 1)
        guard targetIndex != currentIndex else { return }

        lastSwapTimestamp = now
        let destinationOffset = targetIndex > currentIndex ? targetIndex + 1 : targetIndex
        withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
            player.moveQueue(from: IndexSet(integer: currentIndex), to: destinationOffset)
        }
        let updatedEntries = queueEntries
        if updatedEntries.indices.contains(targetIndex) {
            draggingEntryID = updatedEntries[targetIndex].id
        }
        NeiroHaptics.impact(.light)
    }

    private func resetDragState() {
        draggingOriginEntryID = nil
        draggingEntryID = nil
        currentDragTranslationY = 0
        dragStartIndex = 0
    }

    private func resolvedChapterTotalDuration(for context: QueueChapterContext) -> Double? {
        if let trackDuration = context.track.duration, trackDuration > 0 {
            return trackDuration
        }
        if player.currentTrack?.id == context.track.id, player.duration > 0 {
            return player.duration
        }
        return nil
    }

    private func resolvedChapterPosition(for context: QueueChapterContext) -> Double {
        guard player.currentTrack?.id == context.track.id else { return 0 }
        return max(0, player.position)
    }

    private func chapterRangeText(start: Double, end: Double?) -> String {
        let startText = formatChapterTimestamp(start)
        guard let end, end > start else { return startText }
        return "\(startText) – \(formatChapterTimestamp(end))"
    }

    private func formatChapterTimestamp(_ seconds: Double) -> String {
        let total = max(0, Int(seconds))
        let h = total / 3_600
        let m = (total % 3_600) / 60
        let s = total % 60
        return String(format: "%d:%02d:%02d", h, m, s)
    }

    private func formatDuration(_ seconds: Double) -> String {
        let total = max(0, Int(seconds))
        let m = total / 60
        let s = total % 60
        return String(format: "%d:%02d", m, s)
    }
}

private struct QueueChapterContext: Equatable {
    let work: Work
    let track: AudioTrack
    let chapters: [ExternalAudioChapter]
}

/// 队列条目的稳定身份，按音轨出现次序区分重复项以保证排序动画稳定。
private struct QueueEntry: Identifiable {
    let id: String
    let index: Int
    let track: AudioTrack
}

private struct QueueRowFramePreferenceKey: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

/// 正在播放曲目的动态波形指示器；暂停或减少动态效果时静置为均衡三竖条。
private struct QueueAnimatedWaveform: View {
    let isPlaying: Bool
    let color: Color

    var body: some View {
        if isPlaying {
            TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
                bars(at: context.date.timeIntervalSinceReferenceDate)
            }
        } else {
            bars(at: nil)
        }
    }

    private func bars(at time: TimeInterval?) -> some View {
        HStack(alignment: .center, spacing: 2.5) {
            ForEach(0..<3, id: \.self) { index in
                RoundedRectangle(cornerRadius: 1.2, style: .continuous)
                    .fill(color)
                    .frame(width: 2.4, height: barHeight(for: index, at: time))
            }
        }
        .frame(height: 14, alignment: .center)
        .accessibilityHidden(true)
    }

    private func barHeight(for index: Int, at time: TimeInterval?) -> CGFloat {
        guard let time else {
            switch index {
            case 0: return 6
            case 1: return 11
            default: return 8
            }
        }
        let phases: [Double] = [0.0, 1.9, 3.6]
        let rates: [Double] = [5.2, 6.4, 4.7]
        let wave = (sin(time * rates[index] + phases[index]) + 1) * 0.5
        return CGFloat(4.5 + wave * 9.5)
    }
}

#Preview {
    QueueView()
}
