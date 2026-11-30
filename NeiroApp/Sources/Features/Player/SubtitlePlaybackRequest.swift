import Foundation

/// 所有播放界面共享同一次来源解析与时间偏移约定。
struct SubtitlePlaybackRequest {
    let source: SubtitleSource?
    let diagnostic: String?
    let offset: Double
    /// 原文的加载身份，不随显示偏移或其他字幕的入库变化。
    let key: String
    let presentationKey: String
    private let hasTrack: Bool

    @MainActor
    init(track: AudioTrack?, library: SubtitleLibraryStore) {
        let resolved = library.resolution(for: track?.subtitleContext, remoteURL: track?.lyricUrl)
        hasTrack = track != nil
        source = resolved.source
        diagnostic = resolved.diagnostic
        offset = resolved.offset
        let identity = track?.subtitleContext?.stableKey ?? track?.id
        key = LyricsStore.makeKey(trackId: identity, source: resolved.source)
        presentationKey = key + "|offset:\(resolved.offset)"
    }

    func readableDocument(from state: LyricsStore.State) -> SubtitleDocument? {
        guard hasTrack, source != nil, case .loaded(let document) = state,
              document.rawText.contains(where: { !$0.isWhitespace })
                || document.entries.contains(where: { $0.text.contains(where: { !$0.isWhitespace }) })
        else { return nil }
        return document
    }

    func document(from state: LyricsStore.State) -> SubtitleDocument? {
        guard let document = LyricsBackgroundModeStartupPolicy.resolvedDocument(
            state: state, hasTrack: hasTrack, hasSource: source != nil) else { return nil }
        return document.applyingUserOffset(offset)
    }
}

extension SubtitleDocument {
    /// 正值让字幕延后；高亮、点句跳转和 PiP 都使用变换后的同一时间轴。
    func applyingUserOffset(_ offset: Double) -> SubtitleDocument {
        guard offset != 0, offset.isFinite, isSynchronized else { return self }
        let shifted = entries.map { entry in
            TimedSubtitle(id: entry.id, index: entry.index, start: max(0, entry.start + offset),
                          end: max(0, entry.end + offset), text: entry.text)
        }
        return SubtitleDocument(entries: shifted, rawText: rawText,
                                isSynchronized: isSynchronized, diagnostics: diagnostics)
    }
}
