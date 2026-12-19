import SwiftUI

struct SubtitleSelectionView: View {
    let onShowLyrics: () -> Void
    @Environment(SubtitleLibraryStore.self) private var library
    @Environment(LyricsStore.self) private var lyrics
    @Environment(\.dismiss) private var dismiss
    @State private var floatingPanel = FloatingPanelCoordinator()
    @State private var errorMessage: String?
    @State private var previewingCandidate: SubtitleMatchCandidate?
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
                LazyVStack(alignment: .leading, spacing: 14) {
                    if let track = player.currentTrack {
                        Text(TrackTitleFormatter.displayTitle(from: track.title))
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(NeiroTheme.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: .infinity, alignment: .center)

                        selectionControls

                        activeSubtitleSummary(track: track)

                        if let diagnostic = resolution.diagnostic,
                           resolution.status != .disabled && resolution.status != .none {
                            Text(diagnostic.neiroLocalized)
                                .font(.caption)
                                .foregroundStyle(NeiroTheme.textTertiary)
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity)
                        }

                        if !resolution.candidates.isEmpty {
                            localCandidatesSection(track: track)
                        }

                        if let context = track.subtitleContext {
                            timingControls(context: context)
                            if case .remote? = resolution.source {
                                remoteEncodingControls(context: context)
                            }
                        }
                    } else {
                        Text("播放音轨后，可以在这里选择字幕。")
                            .font(.subheadline)
                            .foregroundStyle(NeiroTheme.textSecondary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, 12)
                    }
                    if let errorMessage {
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(NeiroTheme.dangerText)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity)
                    }
                    subtitleActions
                }
                .foregroundStyle(NeiroTheme.textPrimary)
                .padding(.horizontal, 20)
                .padding(.top, 10)
                .padding(.bottom, 24)
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollIndicators(.hidden)
            .background(NeiroTheme.background)
            .neiroSheetHeader(
                title: NeiroLocalization.string("选择字幕")
            )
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
        .sheet(item: $previewingCandidate) { candidate in
            SubtitleAssetView(assetID: candidate.assetID, title: candidate.fileName, showsSheetHeader: true)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .neiroSheetSurface()
        }
    }

    private var selectionControls: some View {
        let isBundledLocal = player.currentTrack?.mediaRoute.isLocal == true
        return HStack(spacing: 8) {
            selectionChoice("自动选择", selection: .automatic)
            selectionChoice(
                isBundledLocal ? LocalizedStringKey("随附字幕") : LocalizedStringKey("在线字幕"),
                selection: .remote,
                isAvailable: player.currentTrack?.lyricUrl != nil
            )
            selectionChoice("关闭字幕", selection: .disabled)
        }
        .disabled(player.currentTrack?.subtitleContext == nil)
    }

    @ViewBuilder
    private func activeSubtitleSummary(track: AudioTrack) -> some View {
        if track.subtitleContext != nil {
            let manualAssetID: String? = {
                if case .asset(let id) = resolution.selection { return id }
                return nil
            }()
            let localAssetID: String? = {
                if case .local(let id, _, _, _) = resolution.source { return id }
                return manualAssetID
            }()
            let bundledFileName: String? = {
                guard localAssetID == nil,
                      case .remote(let rawURL, _) = resolution.source,
                      let url = URL(string: rawURL),
                      url.isFileURL else { return nil }
                return url.lastPathComponent
            }()
            if let assetID = localAssetID,
               !resolution.candidates.contains(where: { $0.assetID == assetID }) {
                let normalizedRJ = SubtitleRJ.normalized(track.subtitleContext?.sourceID)
                let fileName = normalizedRJ.flatMap { rj in
                        library.browseProjection.folders
                            .first(where: { $0.sourceID == rj })
                            .flatMap { library.browseProjection.files(in: $0.groupIDs).first(where: { $0.assetID == assetID })?.title }
                    }
                    ?? NeiroLocalization.string("已选字幕")
                let isManual = manualAssetID != nil
                activeSummaryCard(
                    fileName: fileName,
                    statusKey: isManual ? LocalizedStringKey("手动指定") : LocalizedStringKey("自动匹配"),
                    statusColor: isManual ? NeiroTheme.accentText : NeiroTheme.successText,
                    showsClearButton: isManual
                )
            } else if let bundledFileName {
                activeSummaryCard(
                    fileName: bundledFileName,
                    statusKey: resolution.selection == .automatic ? LocalizedStringKey("自动匹配") : LocalizedStringKey("随附字幕"),
                    statusColor: NeiroTheme.successText,
                    showsClearButton: false
                )
            }
        }
    }

    private func activeSummaryCard(fileName: String,
                                   statusKey: LocalizedStringKey,
                                   statusColor: Color,
                                   showsClearButton: Bool) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(fileName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(statusKey)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(statusColor)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if showsClearButton {
                Button("清除绑定") {
                    select(.automatic)
                }
                .buttonStyle(NeiroCompactTextActionStyle(font: .caption.weight(.semibold)))
                .accessibilityIdentifier("subtitles.selection.clear")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .neiroCardSurface(cornerRadius: 12)
    }

    /// `title` 用 `LocalizedStringKey`：`Text(String)` 是原样显示的重载，不会查语言表。
    private func selectionChoice(_ title: LocalizedStringKey, selection: SubtitleSelection, isAvailable: Bool = true) -> some View {
        let isSelected = resolution.selection == selection
        return Button { select(selection) } label: {
            Text(title)
                .font(.subheadline.weight(isSelected ? .bold : .semibold))
                .foregroundStyle(isSelected ? Color.white : NeiroTheme.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .frame(maxWidth: .infinity, minHeight: 36)
                .background(
                    RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous)
                        .fill(isSelected ? NeiroTheme.accentCrimson : NeiroTheme.surface)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous)
                        .strokeBorder(isSelected ? NeiroTheme.accentCrimson : NeiroTheme.hairline, lineWidth: 0.8)
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isAvailable)
        .opacity(isAvailable ? 1 : 0.38)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func localCandidatesSection(track: AudioTrack) -> some View {
        let isManualSelection: Bool = {
            if case .asset = resolution.selection { return true }
            return false
        }()
        let activeAutoAssetID: String? = {
            if resolution.selection == .automatic,
               case .local(let id, _, _, _) = resolution.source {
                return id
            }
            return nil
        }()
        let headerTitle = [
            NeiroLocalization.string("本地候选"),
            SubtitleRJ.normalized(track.subtitleContext?.sourceID)
        ].compactMap { $0 }.joined(separator: " · ")

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(verbatim: headerTitle)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textSecondary)
                Spacer(minLength: 8)
                if isManualSelection {
                    Button("清除绑定") {
                        select(.automatic)
                    }
                    .buttonStyle(NeiroCompactTextActionStyle(font: .subheadline.weight(.semibold)))
                    .accessibilityIdentifier("subtitles.selection.clear")
                }
            }
            .padding(.horizontal, 2)

            ForEach(resolution.candidates) { candidate in
                let directory = (candidate.relativePath as NSString).deletingLastPathComponent
                let isSelected = resolution.selection == .asset(candidate.assetID)
                    || activeAutoAssetID == candidate.assetID
                Button {
                    select(.asset(candidate.assetID))
                } label: {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(candidate.fileName)
                                .font(.subheadline.weight(isSelected ? .bold : .medium))
                                .foregroundStyle(NeiroTheme.textPrimary)
                                .lineLimit(2)
                                .truncationMode(.tail)
                                .multilineTextAlignment(.leading)

                            HStack(spacing: 5) {
                                Group {
                                    if !candidate.packageName.isEmpty {
                                        Text(verbatim: candidate.packageName)
                                    } else if directory.isEmpty {
                                        Text("作品根目录")
                                    } else {
                                        Text(verbatim: directory)
                                    }
                                }
                                .lineLimit(1)
                                .truncationMode(.middle)

                                if candidate.isAutomaticMatch {
                                    Text("·")
                                    Text("自动推荐")
                                        .foregroundStyle(NeiroTheme.successText)
                                }
                            }
                            .font(.caption)
                            .foregroundStyle(NeiroTheme.textSecondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        if isSelected {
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
                            Text("选用")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(NeiroTheme.accentText)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 11)
                    .background(
                        NeiroTheme.surface,
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                    )
                    .overlay {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(
                                isSelected ? NeiroTheme.accentCrimson : NeiroTheme.hairline,
                                lineWidth: isSelected ? 1.5 : 0.8
                            )
                    }
                    .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .contextMenu {
                    Button {
                        previewingCandidate = candidate
                    } label: {
                        Label("预览字幕", systemImage: "doc.text.magnifyingglass")
                    }
                }
            }
        }
    }

    private var subtitleActions: some View {
        let request = playbackRequest
        let state = lyrics.state(for: request.key)
        let canRead = request.readableDocument(from: state) != nil
        return VStack(spacing: 12) {
            if request.source != nil, case .failed(let message) = state {
                Text(message).font(.caption).foregroundStyle(NeiroTheme.dangerText)
                Button("重试") {
                    if let source = request.source {
                        Task { await lyrics.ensureLoaded(key: request.key, source: source) }
                    }
                }.buttonStyle(NeiroTextActionStyle())
            }
            HStack(spacing: 10) {
                Button(action: onShowLyrics) {
                    Text("查看字幕")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(canRead ? NeiroTheme.textPrimary : NeiroTheme.textTertiary)
                        .lineLimit(1)
                        .padding(.horizontal, 18)
                        .frame(minHeight: 38)
                        .background(
                            RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous)
                                .fill(NeiroTheme.surface)
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous)
                                .strokeBorder(NeiroTheme.hairline, lineWidth: 0.8)
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!canRead)
                .opacity(canRead ? 1 : 0.5)
                .accessibilityIdentifier("subtitles.read")

                NavigationLink {
                    SubtitleLibraryView()
                } label: {
                    Text("管理字幕")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .padding(.horizontal, 18)
                        .frame(minHeight: 38)
                        .background(
                            RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous)
                                .fill(NeiroTheme.accentCrimson)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("subtitles.manage")
            }
        }
        .padding(.top, 4)
        .frame(maxWidth: .infinity, alignment: .center)
    }

    private func timingControls(context: SubtitleTrackContext) -> some View {
        VStack(spacing: 10) {
            HStack {
                Text("字幕偏移")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(NeiroTheme.textSecondary)
                Spacer()
                HStack(spacing: 8) {
                    Text(String(format: NeiroLocalization.string("%+.2f 秒"), resolution.offset))
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .foregroundStyle(NeiroTheme.textPrimary)
                    if abs(resolution.offset) >= 0.01 {
                        Button("归零") {
                            applyOffset(0, context: context)
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(NeiroTheme.accentText)
                        .buttonStyle(.plain)
                        .frame(minWidth: 44, minHeight: 28)
                        .contentShape(Rectangle())
                    }
                }
            }

            HStack(spacing: 6) {
                offsetStepButton(label: "-0.5s", delta: -0.5, context: context)
                offsetStepButton(label: "-0.25s", delta: -0.25, context: context)
                offsetStepButton(label: "+0.25s", delta: 0.25, context: context)
                offsetStepButton(label: "+0.5s", delta: 0.5, context: context)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .neiroCardSurface(cornerRadius: 12)
    }

    private func offsetStepButton(label: String, delta: Double, context: SubtitleTrackContext) -> some View {
        let disabled = delta < 0 ? resolution.offset <= -60 : resolution.offset >= 60
        return Button {
            applyOffset(resolution.offset + delta, context: context)
        } label: {
            Text(verbatim: label)
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(disabled ? NeiroTheme.textTertiary : NeiroTheme.textPrimary)
                .frame(maxWidth: .infinity)
                .frame(height: 32)
                .background(
                    NeiroTheme.controlFill,
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(NeiroTheme.hairline, lineWidth: 0.6)
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.45 : 1)
        .accessibilityLabel(offsetAccessibilityLabel(for: delta))
    }

    private func offsetAccessibilityLabel(for delta: Double) -> LocalizedStringKey {
        if delta <= -0.5 { return "字幕提前 0.5 秒" }
        if delta < 0 { return "字幕提前 0.25 秒" }
        if delta >= 0.5 { return "字幕延后 0.5 秒" }
        return "字幕延后 0.25 秒"
    }

    private func applyOffset(_ target: Double, context: SubtitleTrackContext) {
        let clamped = max(-60, min(60, target))
        do {
            try library.setOffset(clamped, for: context)
            errorMessage = nil
        } catch {
            errorMessage = NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试")
        }
    }

    private func remoteEncodingControls(context: SubtitleTrackContext) -> some View {
        SubtitleEncodingPicker(encoding: resolution.source?.encoding ?? .automatic) { encoding in
            do {
                try library.setRemoteEncoding(encoding, for: context)
                errorMessage = nil
            } catch {
                errorMessage = NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试")
            }
        }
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
