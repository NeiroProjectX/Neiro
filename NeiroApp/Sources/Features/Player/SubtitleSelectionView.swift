import SwiftUI

struct SubtitleSelectionView: View {
    let onShowLyrics: () -> Void
    @Environment(SubtitleLibraryStore.self) private var library
    @Environment(LyricsStore.self) private var lyrics
    @Environment(\.dismiss) private var dismiss
    @State private var floatingPanel = FloatingPanelCoordinator()
    @State private var errorMessage: String?
    private let player = AudioPlayerService.shared

    private var resolution: SubtitleResolvedSelection {
        library.resolution(for: player.currentTrack?.subtitleContext, remoteURL: player.currentTrack?.lyricUrl)
    }

    private var playbackRequest: SubtitlePlaybackRequest {
        SubtitlePlaybackRequest(track: player.currentTrack, library: library)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    if let track = player.currentTrack {
                        Text(track.title).font(.title3.weight(.semibold)).lineLimit(2)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity)
                        selectionControls
                        if let diagnostic = resolution.diagnostic,
                           resolution.status != .disabled && resolution.status != .none {
                            Text(diagnostic).font(.caption).foregroundStyle(NeiroTheme.textSecondary)
                        }
                        if let context = track.subtitleContext {
                            timingControls(context: context)
                            if case .remote? = resolution.source {
                                remoteEncodingControls(context: context)
                            }
                        }
                    } else {
                        Text("播放音轨后，可以在这里选择字幕。")
                            .foregroundStyle(NeiroTheme.textSecondary)
                    }
                    if let errorMessage {
                        Text(errorMessage).font(.subheadline).foregroundStyle(NeiroTheme.dangerText)
                    }
                    if let track = player.currentTrack, !resolution.candidates.isEmpty {
                        candidateFolder(track: track)
                    }
                    subtitleActions
                }
                .foregroundStyle(NeiroTheme.textPrimary)
                .padding(.horizontal, 20)
                .padding(.top, TransparentHeaderStyle.secondary.slotHeight)
                .padding(.bottom, 24)
            }
            .scrollBounceBehavior(.basedOnSize)
            .background(NeiroTheme.background)
            .transparentHeader(.secondary, NeiroLocalization.string("字幕")) { dismiss() }
            .allowsHitTesting(!floatingPanel.isPresented)
        }
        .overlay { FloatingPanelHost() }
        .environment(floatingPanel)
        .environment(\.transparentHeaderContext, .sheet)
        .tint(NeiroTheme.accentText)
        .neiroSheetSurface()
        .presentationDragIndicator(.visible)
        .task(id: playbackRequest.key) {
            let request = playbackRequest
            if let source = request.source { await lyrics.ensureLoaded(key: request.key, source: source) }
        }
    }

    private var selectionControls: some View {
        HStack(spacing: 8) {
            selectionChoice("自动选择", selection: .automatic)
            selectionChoice("在线字幕", selection: .remote, isAvailable: player.currentTrack?.lyricUrl != nil)
            selectionChoice("关闭字幕", selection: .disabled)
        }
        .disabled(player.currentTrack?.subtitleContext == nil)
    }

    /// `title` 用 `LocalizedStringKey`：`Text(String)` 是原样显示的重载，不会查语言表。
    private func selectionChoice(_ title: LocalizedStringKey, selection: SubtitleSelection, isAvailable: Bool = true) -> some View {
        Button { select(selection) } label: {
            Text(title).lineLimit(1).minimumScaleFactor(0.85)
                .frame(maxWidth: .infinity, minHeight: 32)
                .neiroSelection(isSelected: resolution.selection == selection)
                .contentShape(Rectangle())
        }.buttonStyle(.plain)
            .disabled(!isAvailable)
            .opacity(isAvailable ? 1 : 0.38)
            .accessibilityAddTraits(resolution.selection == selection ? .isSelected : [])
    }

    private func candidateFolder(track: AudioTrack) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("本地候选").font(.headline)
            NavigationLink {
                SubtitleCandidateListView()
            } label: {
                HStack(spacing: 12) {
                    SubtitleListIcon(role: .work)
                    VStack(alignment: .leading, spacing: 5) {
                        Text((track.album ?? track.subtitleContext?.sourceID ?? "当前作品").neiroLocalized)
                            .font(.subheadline.weight(.semibold)).lineLimit(1).truncationMode(.tail)
                        Text([track.subtitleContext?.sourceID, "\(resolution.candidates.count) 份字幕"]
                            .compactMap { $0 }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(NeiroTheme.textSecondary)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(NeiroTheme.textTertiary)
                }
                .padding(14).neiroCardSurface(cornerRadius: 12)
            }.buttonStyle(.plain)
                .accessibilityIdentifier("subtitles.candidates.folder")
        }
    }

    private var subtitleActions: some View {
        let request = playbackRequest
        let state = lyrics.state(for: request.key)
        return VStack(spacing: 12) {
            if request.source != nil, case .failed(let message) = state {
                Text(message).font(.caption).foregroundStyle(NeiroTheme.dangerText)
                Button("重试") {
                    if let source = request.source {
                        Task { await lyrics.ensureLoaded(key: request.key, source: source) }
                    }
                }.buttonStyle(NeiroTextActionStyle())
            }
            HStack(spacing: 12) {
                Button(action: onShowLyrics) {
                    HStack(spacing: 6) {
                        SubtitleListIcon(role: .file, tint: .white)
                        Text("查看字幕")
                    }
                }
                .buttonStyle(SubtitleCompactActionStyle())
                .disabled(request.readableDocument(from: state) == nil)
                .accessibilityIdentifier("subtitles.read")

                NavigationLink {
                    SubtitleLibraryView()
                } label: {
                    HStack(spacing: 6) {
                        SubtitleListIcon(role: .manage, tint: .white)
                        Text("管理字幕")
                    }
                }
                .buttonStyle(SubtitleCompactActionStyle())
                .accessibilityIdentifier("subtitles.manage")
            }
        }
        .frame(maxWidth: .infinity, alignment: .center)
    }

    private func timingControls(context: SubtitleTrackContext) -> some View {
        HStack(spacing: 8) {
            Text("字幕偏移").font(.caption).foregroundStyle(NeiroTheme.textSecondary)
            HStack(spacing: 2) {
                offsetButton(systemImage: "minus", delta: -0.25, context: context)
                Text(String(format: "%+.2f 秒", resolution.offset))
                    .font(.subheadline.weight(.medium)).monospacedDigit()
                    .frame(minWidth: 76)
                offsetButton(systemImage: "plus", delta: 0.25, context: context)
            }
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.horizontal, 14).padding(.vertical, 6)
        .neiroCardSurface(cornerRadius: 12)
    }

    private func offsetButton(systemImage: String, delta: Double, context: SubtitleTrackContext) -> some View {
        Button {
            do {
                try library.setOffset(resolution.offset + delta, for: context)
                errorMessage = nil
            } catch {
                errorMessage = NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试")
            }
        } label: {
            Image(systemName: systemImage).font(.subheadline.weight(.semibold))
                .frame(width: 32, height: 30)
                .background(NeiroTheme.controlFill,
                            in: RoundedRectangle(cornerRadius: 6))
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(delta < 0 ? resolution.offset <= -60 : resolution.offset >= 60)
        .accessibilityLabel(delta < 0 ? "字幕提前 0.25 秒" : "字幕延后 0.25 秒")
    }

    private func remoteEncodingControls(context: SubtitleTrackContext) -> some View {
        SubtitleEncodingPicker(encoding: resolution.source?.encoding ?? .automatic) { encoding in
            do {
                try library.setRemoteEncoding(encoding, for: context)
                errorMessage = nil
            } catch {
                errorMessage = NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试")
            }
        }.padding(12).neiroCardSurface(cornerRadius: 12)
    }

    private func select(_ selection: SubtitleSelection) {
        guard let context = player.currentTrack?.subtitleContext else { return }
        do {
            try library.setSelection(selection, for: context)
            errorMessage = nil
        } catch {
            errorMessage = NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试")
        }
    }
}

enum SubtitleCandidateDisambiguation {
    static func details(for candidates: [SubtitleMatchCandidate]) -> [String: String] {
        let groups = Dictionary(grouping: candidates, by: \.fileName)
        var details: [String: String] = [:]
        for group in groups.values where Set(group.map(\.assetID)).count > 1 {
            for candidate in group {
                let directory = (candidate.relativePath as NSString).deletingLastPathComponent
                var lines = ["目录：\(directory.isEmpty ? "作品根目录" : directory)"]
                if !candidate.packageName.isEmpty { lines.append("来源：\(candidate.packageName)") }
                details[candidate.assetID] = lines.joined(separator: "\n")
            }
        }
        return details
    }
}

private struct SubtitleCandidateListView: View {
    @Environment(SubtitleLibraryStore.self) private var library
    @Environment(\.dismiss) private var dismiss
    @State private var errorMessage: String?
    private let player = AudioPlayerService.shared

    private var resolution: SubtitleResolvedSelection {
        library.resolution(for: player.currentTrack?.subtitleContext, remoteURL: player.currentTrack?.lyricUrl)
    }

    var body: some View {
        let resolved = resolution
        let details = SubtitleCandidateDisambiguation.details(for: resolved.candidates)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                if let errorMessage {
                    Text(errorMessage).font(.caption).foregroundStyle(NeiroTheme.dangerText)
                }
                ForEach(resolved.candidates) { candidate in
                    VStack(alignment: .leading, spacing: 0) {
                        Button { select(candidate) } label: {
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(candidate.fileName).font(.subheadline.weight(.semibold)).lineLimit(2)
                                    if let sourceID = player.currentTrack?.subtitleContext?.sourceID {
                                        Text(sourceID).font(.caption).foregroundStyle(NeiroTheme.textSecondary)
                                    }
                                    if let detail = details[candidate.assetID] {
                                        Text(detail).font(.caption).foregroundStyle(NeiroTheme.textSecondary)
                                    }
                                }.frame(maxWidth: .infinity, alignment: .leading)
                                if resolved.selection == .asset(candidate.assetID) {
                                    SubtitleSelectionMark(isSelected: true)
                                }
                            }
                            .padding(16).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        if details[candidate.assetID] != nil {
                            NavigationLink {
                                SubtitleAssetView(assetID: candidate.assetID, title: candidate.fileName)
                            } label: {
                                Label("预览字幕", systemImage: "doc.text.magnifyingglass")
                                    .font(.caption).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                    .padding(.horizontal, 16).padding(.bottom, 8)
                            }
                            .buttonStyle(.plain).foregroundStyle(NeiroTheme.accentText)
                        }
                    }
                    .neiroCardSurface(cornerRadius: 14)
                }
            }
            .foregroundStyle(NeiroTheme.textPrimary)
            .padding(.horizontal, 20)
            .padding(.top, TransparentHeaderStyle.secondary.slotHeight)
            .miniPlayerContentPadding()
        }
        .background(NeiroTheme.background)
        .transparentHeader(.secondary, player.currentTrack?.album
                              ?? NeiroLocalization.string("本地候选")) { dismiss() }
    }

    private func select(_ candidate: SubtitleMatchCandidate) {
        guard let context = player.currentTrack?.subtitleContext else { return }
        do {
            try library.setSelection(.asset(candidate.assetID), for: context)
            dismiss()
        } catch {
            errorMessage = NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试")
        }
    }
}
