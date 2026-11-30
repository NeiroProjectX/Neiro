import SwiftUI

/// 只负责作品关联；文件查看和删除统一留在作品内文件页。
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
    @State private var searchTask: Task<Void, Never>?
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
            LazyVStack(alignment: .leading, spacing: 18) {
                if let currentWork {
                    VStack(spacing: 8) {
                        Text("当前关联 · \(workIdentifier(currentWork))")
                            .font(.caption).foregroundStyle(NeiroTheme.textSecondary)
                            .frame(maxWidth: .infinity)
                            .multilineTextAlignment(.center)
                        workLabel(currentWork, showsIdentifier: false, centered: true)
                    }.padding(16).neiroCardSurface(cornerRadius: 14)
                }
                VStack(alignment: .leading, spacing: 12) {
                    Text("查找作品").font(.headline)
                    HStack(spacing: 10) {
                        HStack(spacing: 8) {
                            Image(systemName: "magnifyingglass").foregroundStyle(NeiroTheme.textSecondary)
                            TextField("RJ 编号或作品名称", text: $query)
                                .textInputAutocapitalization(.never).autocorrectionDisabled()
                                .submitLabel(.search).onSubmit(search)
                        }
                        .padding(12)
                        .background(NeiroTheme.controlFill,
                                    in: RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius))
                        if isSearching { ProgressView() }
                        Button("搜索", action: search)
                            .buttonStyle(SubtitleCompactActionStyle(font: .caption.weight(.semibold))).fixedSize()
                            .disabled(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSearching || api == nil)
                    }
                    if let statusMessage {
                        // 状态文案经 `String` 通道渲染，`Text` 的 `String` 重载按原样显示。
                        Text(statusMessage.neiroLocalized)
                            .font(.caption).foregroundStyle(NeiroTheme.textSecondary)
                            .multilineTextAlignment(.center).frame(maxWidth: .infinity)
                    }
                    if let errorMessage {
                        Text(errorMessage.neiroLocalized)
                            .font(.caption).foregroundStyle(NeiroTheme.dangerText)
                    }
                }.padding(16).neiroCardSurface(cornerRadius: 14)
                if let playingWork, playingWork.identityKey != currentWork?.identityKey {
                    Button { associate(playingWork) } label: {
                        VStack(alignment: .leading, spacing: 8) {
                            Label("使用当前播放作品 · \(workIdentifier(playingWork))", systemImage: "play.circle")
                                .font(.caption.weight(.semibold)).foregroundStyle(NeiroTheme.accentText)
                            workLabel(playingWork, showsIdentifier: false)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16).neiroCardSurface(cornerRadius: 14)
                    }.buttonStyle(.plain)
                }
                ForEach(matches.filter { SubtitleWorkLookup.reference(for: $0).identityKey != currentWork?.identityKey }) { work in
                    Button { associate(SubtitleWorkLookup.reference(for: work)) } label: {
                        workLabel(SubtitleWorkLookup.reference(for: work))
                            .padding(16).neiroCardSurface(cornerRadius: 14)
                    }.buttonStyle(.plain)
                }
            }
            .foregroundStyle(NeiroTheme.textPrimary)
            .padding(.horizontal, 20)
            .padding(.top, TransparentHeaderStyle.secondary.slotHeight)
            .padding(.bottom, 24)
        }
        .background(NeiroTheme.background)
        .transparentHeader(.secondary, NeiroLocalization.string("关联作品")) { dismiss() }
        .onAppear {
            query = initialQuery ?? groups.compactMap(\.detectedSourceID).first ?? titleHint ?? ""
            if initialQuery != nil { search() }
        }
        .onDisappear { searchTask?.cancel() }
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

    private func workLabel(_ work: SubtitleWorkReference, showsIdentifier: Bool = true, centered: Bool = false) -> some View {
        VStack(alignment: centered ? .center : .leading, spacing: 6) {
            Text(work.title).font(.title3.weight(.semibold)).lineLimit(1).truncationMode(.tail)
                .multilineTextAlignment(centered ? .center : .leading)
                .frame(maxWidth: .infinity, alignment: centered ? .center : .leading)
            if showsIdentifier {
                Text(workIdentifier(work)).font(.caption).foregroundStyle(NeiroTheme.textSecondary)
            }
        }.frame(maxWidth: .infinity, alignment: centered ? .center : .leading)
    }

    private func workIdentifier(_ work: SubtitleWorkReference) -> String {
        work.sourceID ?? "API \(work.workID)"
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

    private func search() {
        guard let api else { return }
        let expression = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !expression.isEmpty else { return }
        searchTask?.cancel()
        searchGeneration &+= 1
        let generation = searchGeneration
        searchTask = Task {
            isSearching = true
            errorMessage = nil
            statusMessage = nil
            defer { if generation == searchGeneration { isSearching = false } }
            do {
                let result = try await api.search(expression: SubtitleWorkLookup.searchExpression(for: expression), pageSize: 50)
                guard !Task.isCancelled, generation == searchGeneration else { return }
                matches = result.works
                if matches.isEmpty { statusMessage = "没有找到作品 请检查编号或名称" }
                else if matches.allSatisfy({ SubtitleWorkLookup.reference(for: $0).identityKey == currentWork?.identityKey }) {
                    statusMessage = "已关联此作品"
                } else if result.pagination.hasNextPage { statusMessage = "显示前 50 个结果 请缩小搜索范围" }
            } catch is CancellationError { }
            catch {
                guard !Task.isCancelled, generation == searchGeneration else { return }
                errorMessage = NetworkErrorText.message(for: error, fallback: "操作失败，请稍后重试")
            }
        }
    }
}

struct SubtitleAssetView: View {
    let assetID: String
    let title: String
    @Environment(SubtitleLibraryStore.self) private var library
    @Environment(LyricsStore.self) private var lyrics
    @Environment(\.dismiss) private var dismiss
    @State private var key = ""
    @State private var source: SubtitleSource?
    @State private var errorMessage: String?
    @State private var showRaw = false
    @State private var changingEncoding = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(title).font(.title2.weight(.semibold)).multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity).lineLimit(3).textSelection(.enabled)
                    .accessibilityIdentifier("subtitles.file.title")
                SubtitleModePicker(showRaw: $showRaw)
                SubtitleEncodingPicker(encoding: source?.encoding ?? .automatic, onSelect: changeEncoding)
                    .disabled(changingEncoding || source == nil)
                if let errorMessage {
                    Text(errorMessage.neiroLocalized).foregroundStyle(NeiroTheme.dangerText)
                }
                switch source == nil ? LyricsStore.State.idle : lyrics.state(for: key) {
                case .idle, .loading:
                    if source != nil { ProgressView("加载字幕…") }
                case .failed(let message):
                    Text(message.neiroLocalized).foregroundStyle(NeiroTheme.dangerText)
                case .loaded(let document):
                    SubtitleDiagnosticsView(diagnostics: document.diagnostics)
                    Text(showRaw || !document.isSynchronized
                         ? document.rawText : document.entries.map(\.text).joined(separator: "\n\n"))
                        .font(.body).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .foregroundStyle(NeiroTheme.textPrimary)
            .padding(.horizontal, 20)
            .padding(.top, TransparentHeaderStyle.secondary.slotHeight)
            .miniPlayerContentPadding()
        }
        .background(NeiroTheme.background)
        .transparentHeader(.secondary, NeiroLocalization.string("字幕文件")) { dismiss() }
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
