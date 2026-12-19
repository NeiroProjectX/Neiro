import SwiftUI

/// 章节属于一条完整来源音频；时间轴与点击共用同一份媒体身份判断。
enum SourceAudioChapterPlayback {
    static func targetTrack(for work: Work, tracks: [AudioTrack]) -> AudioTrack? {
        guard work.externalMetadata?.audioChapters.isEmpty == false,
              tracks.count == 1, let track = tracks.first,
              belongsToWork(track, work: work),
              work.externalMetadata?.audioChapters.contains(where: {
                  targetTrack(for: $0, work: work, tracks: tracks) != nil
              }) == true else { return nil }
        return track
    }

    static func targetTrack(for chapter: ExternalAudioChapter, work: Work,
                            tracks: [AudioTrack]) -> AudioTrack? {
        guard validTime(chapter.startTime),
              work.externalMetadata?.audioChapters.contains(chapter) == true else { return nil }
        if let key = chapter.rawTrackKey {
            let candidates = tracks.filter {
                belongsToWork($0, work: work) && $0.validatedSourceTrackRef?.rawTrackKey == key
            }
            return candidates.count == 1 ? candidates.first : nil
        }
        guard tracks.count == 1, let track = tracks.first, belongsToWork(track, work: work) else { return nil }
        return track
    }

    static func activeIndex(for work: Work, target: AudioTrack?, current: AudioTrack?,
                            position: Double) -> Int? {
        activeIndex(for: work, tracks: target.map { [$0] } ?? [], current: current, position: position)
    }

    static func activeIndex(for work: Work, tracks: [AudioTrack], current: AudioTrack?,
                            position: Double) -> Int? {
        guard validTime(position), let chapters = work.externalMetadata?.audioChapters else { return nil }
        return chapters.indices.filter { index in
            let chapter = chapters[index]
            guard chapter.startTime <= position,
                  let target = targetTrack(for: chapter, work: work, tracks: tracks) else { return false }
            return matches(current, target: target, work: work)
        }.max { chapters[$0].startTime < chapters[$1].startTime }
    }

    @MainActor
    @discardableResult
    static func select(_ chapter: ExternalAudioChapter, work: Work, tracks: [AudioTrack],
                       player: AudioPlayerService) -> Bool {
        guard let target = targetTrack(for: chapter, work: work, tracks: tracks) else { return false }
        if matches(player.currentTrack, target: target, work: work) {
            if player.abLoopActive, let slice = player.abLoopSlice,
               chapter.startTime < slice.startSeconds || chapter.startTime >= slice.endSeconds {
                // 跨章节导航须离开旧循环，否则通用 seek 会把起点夹回循环内。
                player.setABLoop(slice: nil)
            }
            player.seek(to: chapter.startTime)
        } else {
            if let index = player.queue.firstIndex(where: { matches($0, target: target, work: work) }) {
                player.playQueue(player.queue, from: index, seekTo: chapter.startTime)
            } else {
                player.playQueue([target], seekTo: chapter.startTime)
            }
        }
        return true
    }

    static func formattedTime(_ seconds: Double) -> String {
        guard validTime(seconds) else { return "时间不可用" }
        let total = Int(seconds)
        return [total / 3_600, total / 60 % 60, total % 60]
            .map { $0 < 10 ? "0\($0)" : String($0) }.joined(separator: ":")
    }

    private static func validTime(_ seconds: Double) -> Bool {
        seconds.isFinite && seconds >= 0 && seconds < Double(Int.max)
    }

    private static func belongsToWork(_ track: AudioTrack, work: Work) -> Bool {
        guard let mount = work.sourceMount, let trackMount = track.sourceMount,
              let reference = track.validatedSourceTrackRef else { return false }
        return trackMount.identityKey == mount.identityKey && reference.work.identityKey == mount.identityKey
    }

    private static func matches(_ current: AudioTrack?, target: AudioTrack, work: Work) -> Bool {
        guard let current, belongsToWork(target, work: work), belongsToWork(current, work: work),
              let currentRef = current.validatedSourceTrackRef,
              let targetRef = target.validatedSourceTrackRef else { return false }
        return currentRef.identityKey == targetRef.identityKey
    }
}

/// 呈现期间保留音频和作品快照，切轨后仍能定位回原先浏览的章节。
struct SourceAudioChaptersRequest: Identifiable {
    let work: Work
    let targetTrack: AudioTrack
    var id: String { targetTrack.id }

    init?(work: Work?, track: AudioTrack?) {
        guard let work, let track,
              let target = SourceAudioChapterPlayback.targetTrack(for: work, tracks: [track]) else { return nil }
        self.work = work
        self.targetTrack = target
    }
}

@MainActor
struct SourceAudioChaptersSheet: View {
    let request: SourceAudioChaptersRequest
    @Environment(\.dismiss) private var dismiss
    @State private var selectionFailed = false
    @State private var floatingPanel = FloatingPanelCoordinator()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(request.work.title)
                    .font(.subheadline)
                    .foregroundStyle(NeiroTheme.textSecondary)
                SourceAudioChaptersView(work: request.work, tracks: [request.targetTrack],
                                        isLoading: false, currentTrackOnly: true) { chapter in
                    selectionFailed = !SourceAudioChapterPlayback.select(
                        chapter, work: request.work, tracks: [request.targetTrack],
                        player: AudioPlayerService.shared)
                }
            }
            .padding(20)
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollIndicators(.hidden)
        .background(NeiroTheme.background)
        .neiroSheetHeader(title: NeiroLocalization.string("音频章节")) {
            Button("完成") { dismiss() }
                .buttonStyle(NeiroTextActionStyle())
        }
        .floatingConfirmation(
            "章节音频暂不可用",
            isPresented: $selectionFailed,
            message: "请重新加载作品后重试。",
            confirmTitle: "好",
            cancelTitle: ""
        ) {}
        .overlay { FloatingPanelHost() }
        .environment(floatingPanel)
        .neiroSheetSurface()
    }
}

/// 外源详情和播放器共用章节列表，保留来源提供的名称与时间点。
@MainActor
struct SourceAudioChaptersView: View {
    let work: Work
    let tracks: [AudioTrack]
    let isLoading: Bool
    var currentTrackOnly = false
    let onSelect: (ExternalAudioChapter) -> Void
    private let player = AudioPlayerService.shared

    private var chapters: [ExternalAudioChapter] { work.externalMetadata?.audioChapters ?? [] }
    private var visibleIndices: [Int] {
        chapters.indices.filter {
            !currentTrackOnly || SourceAudioChapterPlayback.targetTrack(for: chapters[$0], work: work, tracks: tracks) != nil
        }
    }
    private var activeIndex: Int? {
        SourceAudioChapterPlayback.activeIndex(for: work, tracks: tracks,
                                               current: player.currentTrack, position: player.position)
    }

    var body: some View {
        let selectedIndex = activeIndex
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(NeiroTheme.accentCrimson)
                    .frame(width: 3, height: 14)

                Text(String(format: NeiroLocalization.string("章节 · %lld"), Int64(visibleIndices.count)))
                    .font(.headline)
                    .foregroundStyle(NeiroTheme.textPrimary)

                Spacer()

                if let mount = work.sourceMount {
                    Text(verbatim: mount.presentedDomainName)
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .tracking(0.4)
                        .foregroundStyle(NeiroTheme.textTertiary)
                        .lineLimit(1)
                }
            }
            if tracks.isEmpty || isLoading {
                Text(isLoading ? "正在加载章节音频…" : "章节音频暂不可用")
                    .font(.caption)
                    .foregroundStyle(NeiroTheme.textSecondary)
            }
            VStack(spacing: 8) {
                ForEach(visibleIndices, id: \.self) { index in
                    let chapter = chapters[index]
                    if Set(chapters.compactMap(\.rawTrackKey)).count > 1,
                       index == 0 || chapters[index - 1].rawTrackKey != chapter.rawTrackKey,
                       let track = SourceAudioChapterPlayback.targetTrack(for: chapter, work: work, tracks: tracks) {
                        Text(track.title)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(NeiroTheme.textSecondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    chapterRow(chapter, active: selectedIndex == index)
                }
            }
        }
    }

    private func chapterRow(_ chapter: ExternalAudioChapter, active: Bool) -> some View {
        Button { onSelect(chapter) } label: {
            HStack(alignment: .center, spacing: 12) {
                Text(SourceAudioChapterPlayback.formattedTime(chapter.startTime))
                    .font(.system(.caption, design: .monospaced).weight(active ? .semibold : .medium))
                    .foregroundStyle(active ? NeiroTheme.accentText : NeiroTheme.textSecondary)
                    .fixedSize()
                Text(chapter.title)
                    .font(.subheadline.weight(active ? .bold : .regular))
                    .foregroundStyle(NeiroTheme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if active {
                    NowPlayingWaveform(
                        color: NeiroTheme.accentText,
                        isPlaying: player.isPlaying,
                        barWidth: 2.4,
                        spacing: 2,
                        minHeight: 4,
                        maxHeight: 13
                    )
                    .frame(width: 18)
                }
            }
            .padding(.vertical, 12)
            .padding(.leading, 14)
            .padding(.trailing, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .leading) {
                if active {
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                        .fill(NeiroTheme.accentCrimson)
                        .frame(width: 3)
                        .padding(.vertical, 10)
                        .allowsHitTesting(false)
                }
            }
            .background {
                Color.clear
                    .neiroGlassSurface(cornerRadius: 12, interactive: true)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(SourceAudioChapterPlayback.targetTrack(for: chapter, work: work, tracks: tracks) == nil || isLoading)
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityValue(active ? "当前章节" : "")
    }
}
