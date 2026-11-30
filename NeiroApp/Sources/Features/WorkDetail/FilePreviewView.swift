import SwiftUI
import AVKit
import PDFKit
import Observation

/// 预览作品附件，支持文本选择及字幕正文与原文切换。
/// 加载、空内容与失败分别呈现；实体背景避免预览内容透过弹层。
struct FilePreviewView: View {
    let node: TrackNode
    let api: AsmrAPI
    let resolveMedia: (@MainActor () async throws -> ResolvedExternalMedia)?
    let sourcePageURL: URL?
    let previewData: Data?

    @Environment(\.dismiss) private var dismiss
    @State private var media: FilePreviewMediaState

    @MainActor
    init(node: TrackNode, api: AsmrAPI,
         resolveMedia: (@MainActor () async throws -> ResolvedExternalMedia)? = nil,
         mediaState: FilePreviewMediaState? = nil,
         sourcePageURL: URL? = nil, previewData: Data? = nil) {
        self.node = node
        self.api = api
        self.resolveMedia = resolveMedia
        self.sourcePageURL = sourcePageURL
        self.previewData = previewData
        _media = State(initialValue: mediaState ?? FilePreviewMediaState())
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar.fixedSize(horizontal: false, vertical: true).layoutPriority(1)
            Divider().opacity(0.3)
            content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .clipped()
        .background(NeiroTheme.background)
        .environment(\.miniPlayerContentInset, 0)
        .neiroSheetSurface()
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .task(id: PreviewLoadRequest(nodeID: node.id, retry: media.retryID)) {
            await media.resolve(node: node, using: resolveMedia)
        }
        .accessibilityAction(.escape) { dismiss() }
    }

    // MARK: - 顶部紧凑导航

    private var topBar: some View {
        HStack(spacing: 12) {
            Image(systemName: fileIcon)
                .font(.system(size: 18))
                .foregroundStyle(iconColor)
                .frame(width: 26)

            VStack(alignment: .leading, spacing: 8) {
                Text(node.title)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(NeiroTheme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(fileMetaText)
                    .font(.caption2)
                    .foregroundStyle(NeiroTheme.textTertiary)
            }

            Spacer()

            NeiroPanelCloseButton(action: { dismiss() })
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var fileMetaText: String {
        var parts: [String] = [node.fileExtension.uppercased()]
        if let size = node.size { parts.append(formatSize(size)) }
        return parts.joined(separator: " · ")
    }

    private var fileIcon: String {
        if node.isVideoFile { return "film" }
        if node.isImageFile { return "photo" }
        if node.isSubtitleFile { return "captions.bubble" }
        if node.fileExtension == "pdf" { return "doc.richtext" }
        if node.isTextFile { return "doc.text" }
        if node.isAudio { return "music.note" }
        return "doc"
    }

    private var iconColor: Color {
        if node.isAudio { return NeiroTheme.accentText }
        if node.isSubtitleFile { return NeiroTheme.warningText }
        if node.isTextFile { return NeiroTheme.successText }
        if node.isVideoFile || node.isImageFile || node.fileExtension == "pdf" { return NeiroTheme.infoText }
        return NeiroTheme.textSecondary
    }

    // MARK: - 正文

    @ViewBuilder
    private var content: some View {
        if resolveMedia == nil {
            previewContent(node)
        } else {
            switch media.phase {
            case .idle, .loading:
                LoadingView(text: "正在获取文件…")
                    .accessibilityIdentifier("file-preview-resolving")
            case .loaded(let resolvedNode, let context):
                previewContent(resolvedNode, onRetry: { media.retry() })
                    .id(PreviewLoadRequest(nodeID: node.id, retry: media.retryID))
                    .environment(\.sourceRequestContext, context)
            case .failed(let message):
                VStack(spacing: 12) {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .font(.subheadline)
                        .foregroundStyle(NeiroTheme.dangerText)
                        .multilineTextAlignment(.center)
                        .accessibilityIdentifier("file-preview-error")
                    Button("重试") { media.retry() }
                        .buttonStyle(NeiroTextActionStyle())
                        .accessibilityIdentifier("file-preview-retry")
                }
                .padding(20)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    @ViewBuilder
    private func previewContent(_ node: TrackNode, onRetry: (() -> Void)? = nil) -> some View {
        if node.fileExtension == "pdf" {
            PDFPreview(node: node, onRetry: onRetry)
        } else if node.isImageFile {
            ImagePreview(node: node, onRetry: onRetry)
        } else if node.isSubtitleFile || node.isTextFile {
            // 显式兼容字幕文件（vtt/srt/lrc），即使 isTextFile 定义变更也不落入 Other
            TextPreview(node: node, initialData: previewData, onRetry: onRetry)
        } else if node.isVideoFile {
            VideoPreview(node: node, onRetry: onRetry, isExternalSource: resolveMedia != nil,
                         sourcePageURL: sourcePageURL)
        } else {
            OtherFilePreview(node: node)
        }
    }

    private struct PreviewLoadRequest: Hashable {
        let nodeID: String
        let retry: Int
    }

    private func formatSize(_ bytes: Int) -> String {
        let f = Double(bytes)
        if f > 1_000_000 { return String(format: "%.1f MB", f / 1_000_000) }
        if f > 1_000 { return String(format: "%.1f KB", f / 1_000) }
        return "\(bytes) B"
    }
}

/// 只管理来源地址的解析阶段；媒体数据仍由各预览复用既有加载器。
@MainActor
@Observable
final class FilePreviewMediaState {
    enum Phase {
        case idle, loading
        case loaded(TrackNode, SourceRequestContext)
        case failed(String)
    }

    private(set) var phase = Phase.idle
    private(set) var retryID = 0

    func retry() {
        phase = .loading
        retryID += 1
    }

    func resolve(node: TrackNode,
                 using resolveMedia: (@MainActor () async throws -> ResolvedExternalMedia)?) async {
        guard let resolveMedia else { return }
        let requestRevision = retryID
        phase = .loading
        do {
            let media = try await resolveMedia()
            guard !Task.isCancelled, requestRevision == retryID else { return }
            guard media.url.scheme?.lowercased() == "https", media.url.host?.isEmpty == false else {
                throw ExternalSourceError.unsupportedMedia
            }
            let resolvedNode = try TrackNode(
                type: node.type, title: node.title, hash: node.hash,
                work: node.work, workTitle: node.workTitle,
                mediaStreamUrl: media.url.absoluteString, mediaDownloadUrl: media.url.absoluteString,
                size: node.size, duration: node.duration, children: node.children,
                sourceTrackMount: node.sourceTrackMount, sourceModifiedAt: node.sourceModifiedAt)
            let context = SourceRequestContext(userAgent: media.userAgent, referer: nil,
                                               additionalHeaders: media.headers)
            phase = .loaded(resolvedNode, context)
        } catch {
            guard !Task.isCancelled, requestRevision == retryID else { return }
            phase = .failed(NetworkErrorText.message(for: error))
        }
    }
}

// MARK: - 图片预览（主题画布 + 双指缩放 + 平移）

/// 加载原始图片并支持缩放与平移预览。
private struct ImagePreview: View {
    let node: TrackNode
    let onRetry: (() -> Void)?
    @Environment(\.colorScheme) private var colorScheme
    /// 附件所属来源的请求上下文；外源附件不携带 asmr.one 的 Referer。
    @Environment(\.sourceRequestContext) private var sourceRequestContext
    @State private var loader = MediaDataLoader()
    @State private var scale: CGFloat = 1.0
    @State private var lastScale: CGFloat = 1.0
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero

    private var url: URL? { mediaURL(node) }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                NeiroTheme.background.ignoresSafeArea()
                switch loader.state {
                case .idle, .loading:
                    VStack(spacing: 12) {
                        ProgressView().controlSize(.large).tint(NeiroTheme.textPrimary)
                        Text("加载图片…")
                            .font(.subheadline)
                            .foregroundStyle(NeiroTheme.textSecondary)
                        if loader.elapsedSeconds > 0 {
                            Text("已等待 \(loader.elapsedSeconds) 秒")
                                .font(.caption2)
                                .foregroundStyle(NeiroTheme.textSecondary)
                        }
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                case .loaded(let data):
                    if let image = MediaDataLoader.image(from: data, fileExtension: node.fileExtension) {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFit()
                            .background(NeiroTheme.surface)
                            .shadow(color: .black.opacity(colorScheme == .dark ? 0.24 : 0.10), radius: 6, y: 2)
                            .frame(width: geo.size.width, height: geo.size.height)
                            .scaleEffect(scale)
                            .offset(offset)
                            .gesture(
                                SimultaneousGesture(
                                    MagnificationGesture()
                                        .onChanged { value in
                                            scale = max(1, min(5, lastScale * value))
                                        }
                                        .onEnded { _ in
                                            lastScale = scale
                                            if scale <= 1.01 {
                                                withAnimation(.spring(duration: 0.3)) {
                                                    scale = 1; lastScale = 1
                                                    offset = .zero; lastOffset = .zero
                                                }
                                            } else {
                                                // 缩放后重新 clamp offset，避免越界
                                                offset = clampedOffset(offset, canvas: geo.size)
                                                lastOffset = offset
                                            }
                                        },
                                    DragGesture()
                                        .onChanged { value in
                                            guard scale > 1 else { return }
                                            let raw = CGSize(
                                                width: lastOffset.width + value.translation.width,
                                                height: lastOffset.height + value.translation.height)
                                            offset = clampedOffset(raw, canvas: geo.size)
                                        }
                                        .onEnded { _ in
                                            lastOffset = offset
                                        }
                                )
                            )
                            .onTapGesture(count: 2) {
                                withAnimation(.spring(duration: 0.3)) {
                                    if scale > 1.5 {
                                        scale = 1; lastScale = 1
                                        offset = .zero; lastOffset = .zero
                                    } else {
                                        scale = 2.5; lastScale = 2.5
                                        offset = .zero; lastOffset = .zero
                                    }
                                }
                            }
                    } else {
                        errorView(NeiroLocalization.string("无法解析图片"))
                    }
                case .error(let msg):
                    errorView(msg)
                }
            }
            // 裁切在画布内，不覆盖顶部文件信息栏（由父 VStack topBar 控制）
            .clipped()
        }
        .task(id: node.id) {
            if case .idle = loader.state, let url { await loader.load(from: url.absoluteString, context: sourceRequestContext) }
        }
    }

    private func errorView(_ msg: String) -> some View {
        ZStack {
            NeiroTheme.background.ignoresSafeArea()
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 36))
                    .foregroundStyle(NeiroTheme.textSecondary)
                Text(msg).font(.subheadline).foregroundStyle(NeiroTheme.textSecondary)
                Button {
                    if let onRetry { onRetry(); return }
                    loader.reset()
                    if let url { Task { await loader.load(from: url.absoluteString, context: sourceRequestContext) } }
                } label: {
                    Text("重试")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(NeiroTheme.textPrimary)
                        .frame(minHeight: 44)
                }
                .buttonStyle(.plain)
            }
        }
    }

    /// 按画布尺寸与 scale 计算最大 offset 并 clamp，防止图片永久拖出画布。
    private func clampedOffset(_ raw: CGSize, canvas: CGSize) -> CGSize {
        guard scale > 1 else { return .zero }
        let maxX = max(0, (canvas.width * (scale - 1)) / 2)
        let maxY = max(0, (canvas.height * (scale - 1)) / 2)
        return CGSize(
            width: min(max(raw.width, -maxX), maxX),
            height: min(max(raw.height, -maxY), maxY))
    }
}

// MARK: - 文本预览（圆角卡片 + 正文/原文切换）

/// 预览文本附件，支持字幕时间戳清理与原文切换。
private struct TextPreview: View {
    let node: TrackNode
    var initialData: Data? = nil
    let onRetry: (() -> Void)?
    /// 附件所属来源的请求上下文；外源附件不携带 asmr.one 的 Referer。
    @Environment(\.sourceRequestContext) private var sourceRequestContext
    @State private var loader = MediaDataLoader()

    private var url: URL? { mediaURL(node) }
    private var isSubtitle: Bool { node.isSubtitleFile }

    var body: some View {
        Group {
            switch initialData.map(MediaDataLoader.LoadState.loaded) ?? loader.state {
            case .idle, .loading:
                LoadingView(text: "加载文本…")
            case .loaded(let data):
                SubtitleDecodedPreview(data: data, fileExtension: node.fileExtension, isSubtitle: isSubtitle)
            case .error(let msg):
                errorView(msg)
            }
        }
        .task(id: node.id) {
            if initialData == nil, case .idle = loader.state, let url {
                await loader.load(from: url.absoluteString, context: sourceRequestContext)
            }
        }
    }

    private func errorView(_ message: String) -> some View {
        VStack(spacing: 16) {
            Text(message).font(.subheadline).foregroundStyle(NeiroTheme.textSecondary)
            Button("重试") {
                if let onRetry { onRetry(); return }
                loader.reset()
                if let url { Task { await loader.load(from: url.absoluteString, context: sourceRequestContext) } }
            }
            .buttonStyle(NeiroTextActionStyle())
        }.padding(20)
    }
}

/// 解码只随输入变化执行，避免布局、菜单或滚动更新反复在主线程解析。
private struct SubtitleDecodedPreview: View {
    let data: Data
    let fileExtension: String
    let isSubtitle: Bool
    @State private var showRaw = false
    @State private var encoding: SubtitleTextEncoding = .automatic
    @State private var document: SubtitleDocument?
    @State private var failure: String?

    private struct Request: Equatable, Sendable {
        let data: Data
        let fileExtension: String
        let encoding: SubtitleTextEncoding
    }

    var body: some View {
        Group {
            if let document {
                contentCard(document)
            } else if let failure {
                VStack(spacing: 16) {
                    Text(failure).font(.subheadline).foregroundStyle(NeiroTheme.dangerText)
                    encodingPicker
                }.padding(20)
            } else {
                LoadingView(text: "解析文本…")
            }
        }
        .task(id: Request(data: data, fileExtension: fileExtension, encoding: encoding)) {
            document = nil
            failure = nil
            let request = Request(data: data, fileExtension: fileExtension, encoding: encoding)
            do {
                let decoded = try await Task.detached(priority: .userInitiated) {
                    try SubtitleTextDecoder.document(from: request.data, encoding: request.encoding,
                                                     fileExtension: request.fileExtension)
                }.value
                guard !Task.isCancelled else { return }
                document = decoded
            } catch {
                guard !Task.isCancelled else { return }
                failure = NetworkErrorText.message(for: error, fallback: "操作失败，请稍后重试")
            }
        }
    }

    private var encodingPicker: some View {
        SubtitleEncodingPicker(encoding: encoding) { encoding = $0 }
    }

    private func contentCard(_ document: SubtitleDocument) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if isSubtitle {
                    SubtitleModePicker(showRaw: $showRaw)
                }
                encodingPicker
                SubtitleDiagnosticsView(diagnostics: document.diagnostics)
                Text(showRaw || !document.isSynchronized
                     ? document.rawText : document.entries.map(\.text).joined(separator: "\n\n"))
                    .font(.system(size: 15))
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .padding(.horizontal, 16)
            .padding(.top, 16)
            .miniPlayerContentPadding()
        }
        .neiroCardSurface(cornerRadius: 14)
        .padding(.horizontal, 16)
    }

}

// MARK: - 视频预览（AVKit）

/// 预览视频附件，并随视图生命周期管理播放器。
private struct VideoPreview: View {
    let node: TrackNode
    let onRetry: (() -> Void)?
    let isExternalSource: Bool
    let sourcePageURL: URL?
    @Environment(\.sourceRequestContext) private var sourceRequestContext
    @State private var player: AVPlayer?
    @State private var playbackFailure: VideoPreviewFailure?
    @State private var playlistPlayback: HLSPlaylistPlayback?
    @State private var isPreparing = false
    @State private var retryID = 0
    @State private var loadID = UUID()

    private var url: URL? { mediaURL(node) }

    var body: some View {
        ZStack {
            if let failure = playbackFailure {
                VStack(spacing: 12) {
                    Label(failure.message, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(NeiroTheme.dangerText)
                        .multilineTextAlignment(.center)
                    Button("重试") {
                        if let onRetry { onRetry() }
                        else {
                            playbackFailure = nil
                            player = nil
                            retryID += 1
                        }
                    }
                        .buttonStyle(NeiroTextActionStyle())
                    if let sourcePageURL {
                        Link("在源站查看", destination: sourcePageURL)
                            .buttonStyle(NeiroTextActionStyle())
                    }
                    if !failure.diagnostics.isEmpty {
                        DisclosureGroup("错误详情") {
                            Text(failure.diagnostics)
                                .font(.caption)
                                .foregroundStyle(NeiroTheme.textSecondary)
                                .textSelection(.enabled)
                        }
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let player, let item = player.currentItem {
                Group {
                    if isExternalSource {
                        NativeVideoPreview(player: player)
                            .id(ObjectIdentifier(player))
                    } else {
                        VideoPlayer(player: player)
                    }
                }
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .padding(16)
                    .onReceive(item.publisher(for: \.status)) { status in
                        guard status == .failed else { return }
                        player.pause()
                        playlistPlayback?.stop()
                        playbackFailure = VideoPreviewFailure(error: item.error,
                            isExternalHLS: isExternalSource && node.fileExtension == "m3u8",
                            comments: item.errorLog()?.events.map(\.errorComment) ?? [])
                    }
                    .onReceive(NotificationCenter.default.publisher(
                        for: .AVPlayerItemFailedToPlayToEndTime, object: item)) { notification in
                        player.pause()
                        playlistPlayback?.stop()
                        let error = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
                        playbackFailure = VideoPreviewFailure(error: error ?? item.error,
                            isExternalHLS: isExternalSource && node.fileExtension == "m3u8",
                            comments: item.errorLog()?.events.map(\.errorComment) ?? [])
                    }
            } else if isPreparing {
                LoadingView(text: "正在准备视频…")
            } else {
                EmptyStateView(title: "无法播放",
                               systemImage: "exclamationmark.triangle",
                               message: "视频地址不可用")
            }
        }
        // 系统全屏会暂时遮盖行内界面，外源播放项只在首次出现时创建。
        .task(id: retryID) {
            if !isExternalSource || (player == nil && playbackFailure == nil) { await setupPlayer() }
        }
        .onDisappear { if !isExternalSource { player?.pause() } }
    }

    @MainActor
    private func setupPlayer() async {
        guard let url else { return }
        let requestID = UUID()
        loadID = requestID
        isPreparing = true
        defer { if loadID == requestID { isPreparing = false } }
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        playlistPlayback?.stop()
        playlistPlayback = nil
        playbackFailure = nil
        do {
            let playlist: HLSPlaylistPlayback?
            if isExternalSource && node.fileExtension == "m3u8" {
                playlist = try await HLSPlaylistPlayback.prepare(url: url, context: sourceRequestContext)
            } else {
                playlist = nil
            }
            guard !Task.isCancelled, loadID == requestID else { playlist?.stop(); return }
            var request = URLRequest(url: url)
            sourceRequestContext.apply(to: &request)
            let asset = AVURLAsset(url: playlist?.url ?? url, options: [
                AVURLAssetHTTPUserAgentKey: request.value(forHTTPHeaderField: "User-Agent") ?? sourceRequestContext.userAgent,
                "AVURLAssetHTTPHeaderFieldsKey": request.allHTTPHeaderFields ?? [:]
            ])
            let p = AVPlayer(playerItem: AVPlayerItem(asset: asset))
            // 与播放器共用 SwiftUI 状态寿命；系统全屏遮盖行内预览时仍保留清单。
            playlistPlayback = playlist
            player = p
            AudioPlayerService.shared.pause()
            p.play()
        } catch {
            guard !Task.isCancelled, loadID == requestID else { return }
            playbackFailure = VideoPreviewFailure(error: error,
                isExternalHLS: isExternalSource && node.fileExtension == "m3u8")
        }
    }
}

/// 封装视频预览错误与底层诊断信息。
struct VideoPreviewFailure {
    let error: NSError?
    let isExternalHLS: Bool
    let comments: [String?]

    init(error: Error?, isExternalHLS: Bool, comments: [String?] = []) {
        self.error = error.map { $0 as NSError }
        self.isExternalHLS = isExternalHLS
        self.comments = comments
    }

    var message: String {
        if isExternalHLS {
            return "系统播放器无法读取源站视频。播放清单、分片地址或媒体格式可能不兼容，请重试或在源站查看。"
        }
        guard let error else {
            return NeiroLocalization.string("音频或视频播放失败，请重试")
        }
        return NetworkErrorText.message(for: error, fallback: "音频或视频播放失败，请重试")
    }

    var diagnostics: String {
        var lines: [String] = []
        var current = error
        for _ in 0..<4 {
            guard let item = current else { break }
            lines.append("\(item.domain) (\(item.code))")
            current = item.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        for comment in comments.compactMap({ $0 }).suffix(3) {
            let bounded = String(comment.prefix(500))
            lines.append(bounded.replacingOccurrences(of: #"https?://\S+"#, with: "[资源地址]", options: .regularExpression))
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - 其他文件

/// 展示未支持附件的文件信息与可用操作。
private struct OtherFilePreview: View {
    let node: TrackNode

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                InlineEmptyState(title: LocalizedStringKey(node.title), systemImage: "doc")

                VStack(spacing: 8) {
                    if let size = node.size {
                        Label(formatSize(size), systemImage: "internaldrive")
                            .font(.subheadline)
                    }
                    if let dur = node.duration, dur > 0 {
                        Label(String(format: NeiroLocalization.string("%lld 秒"), Int(dur)), systemImage: "clock")
                            .font(.subheadline)
                    }
                    if let hash = node.hash {
                        Label(hash, systemImage: "number")
                            .font(.caption)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .foregroundStyle(NeiroTheme.textSecondary)
                .frame(maxWidth: .infinity)

                if let url = URL(string: node.mediaDownloadUrl ?? "") {
                    Link(destination: url) {
                        Label("下载文件", systemImage: "arrow.down.circle")
                            .font(.system(size: 16, weight: .semibold))
                    }
                }
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(20)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func formatSize(_ bytes: Int) -> String {
        let f = Double(bytes)
        if f > 1_000_000 { return String(format: "%.1f MB", f / 1_000_000) }
        if f > 1_000 { return String(format: "%.1f KB", f / 1_000) }
        return "\(bytes) B"
    }
}

// MARK: - PDF 预览（PDFKit）

/// 加载 PDF 附件并区分加载、失败与文档展示状态。
private struct PDFPreview: View {
    let node: TrackNode
    let onRetry: (() -> Void)?
    /// 附件所属来源的请求上下文；外源附件不携带 asmr.one 的 Referer。
    @Environment(\.sourceRequestContext) private var sourceRequestContext
    @State private var loader = MediaDataLoader()

    private var url: URL? { mediaURL(node) }

    var body: some View {
        Group {
            if let url {
                switch loader.state {
                case .idle, .loading:
                    VStack(spacing: 12) {
                        ProgressView().controlSize(.large)
                        Text("加载 PDF…")
                            .font(.subheadline)
                            .foregroundStyle(NeiroTheme.textSecondary)
                        if loader.elapsedSeconds > 0 {
                            Text("已等待 \(loader.elapsedSeconds) 秒")
                                .font(.caption2)
                                .foregroundStyle(NeiroTheme.textTertiary)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                case .loaded(let data):
                    // 文档由子视图状态持有，避免父视图刷新时反复解析并重置阅读位置。
                    PDFLoadedView(data: data, node: node, onRetry: onRetry)
                case .error(let msg):
                    pdfErrorView(msg)
                }
            } else {
                noUrlView
            }
        }
        .task(id: node.id) {
            if case .idle = loader.state, let url { await loader.load(from: url.absoluteString, context: sourceRequestContext) }
        }
    }

    /// 解析失败/网络失败：显示错误及下载 Link，保留下载入口。
    private func pdfErrorView(_ msg: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 36))
                .foregroundStyle(NeiroTheme.textSecondary)
            Text(msg).font(.subheadline).foregroundStyle(NeiroTheme.textSecondary)
            if let dl = node.mediaDownloadUrl, let url = URL(string: dl) {
                Link(destination: url) {
                    Label("下载文件", systemImage: "arrow.down.circle")
                        .font(.system(size: 16, weight: .semibold))
                }
            }
            Button {
                if let onRetry { onRetry(); return }
                loader.reset()
                if let url { Task { await loader.load(from: url.absoluteString, context: sourceRequestContext) } }
            } label: {
                Text("重试")
            }
            .buttonStyle(NeiroTextActionStyle())
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var noUrlView: some View {
        VStack(spacing: 12) {
            Image(systemName: "doc.richtext")
                .font(.system(size: 36))
                .foregroundStyle(NeiroTheme.textSecondary)
            Text("预览不可用")
                .font(.subheadline)
                .foregroundStyle(NeiroTheme.textSecondary)
            if let dl = node.mediaDownloadUrl, let url = URL(string: dl) {
                Link(destination: url) {
                    Label("下载文件", systemImage: "arrow.down.circle")
                        .font(.system(size: 16, weight: .semibold))
                }
            }
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// 在视图生命周期内持有已解析的 PDF，避免 body 重建重置阅读位置。
private struct PDFLoadedView: View {
    let data: Data
    let node: TrackNode
    let onRetry: (() -> Void)?
    @State private var document: PDFDocument?
    @State private var parseFailed = false

    var body: some View {
        Group {
            if let document {
                PDFViewRepresentable(document: document)
            } else if parseFailed {
                parseErrorView
            } else {
                ProgressView().controlSize(.large)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: data) {
            guard document == nil, !parseFailed else { return }
            if let doc = PDFDocument(data: data) {
                document = doc
            } else {
                parseFailed = true
            }
        }
    }

    /// 解析失败视图，提供重试操作与下载入口。
    private var parseErrorView: some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 36))
                .foregroundStyle(NeiroTheme.textSecondary)
            Text("无法解析 PDF")
                .font(.subheadline)
                .foregroundStyle(NeiroTheme.textSecondary)
            if let onRetry {
                Button("重试", action: onRetry)
                    .buttonStyle(NeiroTextActionStyle())
                    .accessibilityIdentifier("file-preview-retry")
            }
            if let dl = node.mediaDownloadUrl, let url = URL(string: dl) {
                Link(destination: url) {
                    Label("下载文件", systemImage: "arrow.down.circle")
                        .font(.system(size: 16, weight: .semibold))
                }
            }
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// UIViewRepresentable 承载 PDFKit PDFView。仅在 document 变化时赋值，避免滚动缩放被 update 重置。
private struct PDFViewRepresentable: UIViewRepresentable {
    let document: PDFDocument

    func makeUIView(context: Context) -> PDFView {
        let pdfView = PDFView()
        pdfView.autoScales = true
        pdfView.displayDirection = .vertical
        pdfView.displayMode = .singlePageContinuous
        pdfView.document = document
        FilePreviewAppearance.apply(to: pdfView, colorScheme: context.environment.colorScheme)
        return pdfView
    }

    func updateUIView(_ uiView: PDFView, context: Context) {
        FilePreviewAppearance.apply(to: uiView, colorScheme: context.environment.colorScheme)
        if uiView.document !== document {
            uiView.document = document
        }
    }
}

/// PDFKit 画布明确继承 SwiftUI 外观，不改文档页面本身的色彩与阅读位置。
enum FilePreviewAppearance {
    @MainActor
    static func apply(to pdfView: PDFView, colorScheme: ColorScheme) {
        let style: UIUserInterfaceStyle = colorScheme == .dark ? .dark : .light
        pdfView.overrideUserInterfaceStyle = style
        pdfView.backgroundColor = UIColor(NeiroTheme.background)
            .resolvedColor(with: UITraitCollection(userInterfaceStyle: style))
    }
}

// MARK: - 辅助：构造媒体 URL

private func mediaURL(_ node: TrackNode) -> URL? {
    if let s = node.mediaStreamUrl, !s.isEmpty { return URL(string: s) }
    if let s = node.mediaDownloadUrl, !s.isEmpty { return URL(string: s) }
    return nil
}
