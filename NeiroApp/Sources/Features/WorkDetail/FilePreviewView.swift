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
            content
                .frame(minHeight: 0)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .clipped()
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
                Text(TrackNodeFileStyle.displayTitle(for: node))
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
        .padding(.leading, 16)
        .padding(.trailing, 20)
        .padding(.top, 22)
        .padding(.bottom, 12)
    }

    private var fileMetaText: String {
        var parts: [String] = [node.fileExtension.uppercased()]
        if let size = node.size { parts.append(formatSize(size)) }
        return parts.joined(separator: " · ")
    }

    private var fileIcon: String {
        TrackNodeFileStyle.iconName(for: node)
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
            let isResolving: Bool = switch media.phase {
            case .idle, .loading: true
            case .loaded, .failed: false
            }
            NeiroSkeletonCrossfade(isLoading: isResolving) {
                FilePreviewSkeleton(kind: .resolving)
                    .accessibilityIdentifier("file-preview-resolving")
            } content: {
                switch media.phase {
                case .idle, .loading:
                    EmptyView()
                case .loaded(let resolvedNode, let context):
                    previewContent(resolvedNode, onRetry: { media.retry() })
                        .id(PreviewLoadRequest(nodeID: node.id, retry: media.retryID))
                        .environment(\.sourceRequestContext, context)
                case .failed(let message):
                    FilePreviewErrorView(
                        title: "无法读取文件地址",
                        message: LocalizedStringKey(message),
                        onRetry: { media.retry() }
                    )
                    .accessibilityIdentifier("file-preview-error")
                }
            }
        }
    }

    @ViewBuilder
    private func previewContent(_ node: TrackNode, onRetry: (() -> Void)? = nil) -> some View {
        if node.fileExtension == "pdf" {
            PDFPreview(node: node, onRetry: onRetry)
        } else if node.isImageFile {
            ImagePreview(node: node, sourcePageURL: sourcePageURL, onRetry: onRetry)
        } else if node.isSubtitleFile || node.isTextFile {
            // 显式兼容字幕文件（vtt/srt/lrc），即使 isTextFile 定义变更也不落入 Other
            TextPreview(node: node, initialData: previewData, onRetry: onRetry)
        } else if node.isNativelyPlayableVideoFile {
            VideoPreview(node: node, onRetry: onRetry, isExternalSource: resolveMedia != nil,
                         sourcePageURL: sourcePageURL)
        } else {
            OtherFilePreview(node: node, sourcePageURL: sourcePageURL)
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
                sourceTrackMount: node.sourceTrackMount, sourceModifiedAt: node.sourceModifiedAt,
                formatHint: node.formatHint)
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
    let sourcePageURL: URL?
    let onRetry: (() -> Void)?
    /// 附件所属来源的请求上下文；外源附件不携带 asmr.one 的 Referer。
    @Environment(\.sourceRequestContext) private var sourceRequestContext
    @State private var loader = MediaDataLoader()
    @State private var scale: CGFloat = 1.0
    @State private var lastScale: CGFloat = 1.0
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero

    private var url: URL? { mediaURL(node) }

    var body: some View {
        FilePreviewFramedContainer {
            GeometryReader { geo in
                ZStack {
                    NeiroTheme.surface
                    switch loader.state {
                    case .idle, .loading:
                        VStack {
                            Spacer(minLength: 0)
                            NeiroSkeletonBlock(cornerRadius: 12)
                                .aspectRatio(4 / 3, contentMode: .fit)
                            Spacer(minLength: 0)
                        }
                        .padding(16)
                        .frame(width: geo.size.width, height: geo.size.height)
                    case .loaded(let data):
                        if let image = MediaDataLoader.image(from: data, fileExtension: node.fileExtension) {
                            Image(uiImage: image)
                                .resizable()
                                .scaledToFit()
                                .frame(width: max(0, geo.size.width - 20), height: max(0, geo.size.height - 20))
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
                .clipped()
            }
        }
        .task(id: node.id) {
            if case .idle = loader.state, let url { await loader.load(from: url.absoluteString, context: sourceRequestContext) }
        }
    }

    private func errorView(_ msg: String) -> some View {
        let fallbackURL = sourcePageURL ?? downloadURL
        let linkTitle: LocalizedStringKey? = fallbackURL == nil
            ? nil
            : (sourcePageURL != nil ? "在源站查看" : "下载文件")
        return FilePreviewErrorView(
            title: "图片加载失败",
            message: LocalizedStringKey(msg),
            onRetry: {
                if let onRetry { onRetry(); return }
                loader.reset()
                if let url { Task { await loader.load(from: url.absoluteString, context: sourceRequestContext) } }
            },
            secondaryLinkTitle: linkTitle,
            secondaryLinkURL: fallbackURL
        )
    }

    private var downloadURL: URL? {
        guard let raw = node.mediaDownloadUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        return SelfHostedServerStore.resolveURLString(raw, against: SelfHostedServerStore.shared.activeServer?.baseURL)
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

// MARK: - 文本与 Markdown 预览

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

    private var isMarkdown: Bool {
        ["md", "markdown"].contains(node.fileExtension.lowercased())
    }

    var body: some View {
        let currentState = initialData.map(MediaDataLoader.LoadState.loaded) ?? loader.state
        let isTextLoading: Bool = switch currentState {
        case .idle, .loading: true
        case .loaded, .error: false
        }
        NeiroSkeletonCrossfade(isLoading: isTextLoading) {
            FilePreviewSkeleton(kind: .text, showsModeBar: isSubtitle || isMarkdown, showsEncodingBar: true)
        } content: {
            switch currentState {
            case .idle, .loading:
                EmptyView()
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
        FilePreviewErrorView(
            title: "文本读取失败",
            message: LocalizedStringKey(message),
            onRetry: {
                if let onRetry { onRetry(); return }
                loader.reset()
                if let url { Task { await loader.load(from: url.absoluteString, context: sourceRequestContext) } }
            }
        )
    }
}

/// 解码只随输入变化执行，避免布局、菜单或滚动更新反复在主线程解析。
private struct SubtitleDecodedPreview: View {
    let data: Data
    let fileExtension: String
    let isSubtitle: Bool
    @State private var showRaw = false
    @State private var encoding: SubtitleTextEncoding = .automatic
    @State private var isEncodingExpanded = false
    @State private var document: SubtitleDocument?
    @State private var failure: String?

    private var isMarkdown: Bool {
        ["md", "markdown"].contains(fileExtension.lowercased())
    }

    private struct Request: Equatable, Sendable {
        let data: Data
        let fileExtension: String
        let encoding: SubtitleTextEncoding
    }

    var body: some View {
        NeiroSkeletonCrossfade(isLoading: document == nil && failure == nil) {
            FilePreviewSkeleton(kind: .text, showsModeBar: isSubtitle || isMarkdown, showsEncodingBar: true)
        } content: {
            if let document {
                contentCard(document)
            } else if let failure {
                VStack(spacing: 16) {
                    Text(failure).font(.subheadline).foregroundStyle(NeiroTheme.dangerText)
                    encodingPicker
                }.padding(20)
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
        FilePreviewFramedContainer {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if isSubtitle || isMarkdown {
                        SubtitleInlineModeEncodingBar(
                            showRaw: $showRaw,
                            encoding: encoding,
                            isEncodingExpanded: $isEncodingExpanded
                        )
                    } else {
                        encodingPicker
                    }
                    if isEncodingExpanded && (isSubtitle || isMarkdown) {
                        Divider()
                        SubtitleEncodingMatrix(encoding: encoding) { selected in
                            encoding = selected
                            withAnimation(.easeInOut(duration: 0.16)) {
                                isEncodingExpanded = false
                            }
                        }
                    }
                    if !document.diagnostics.isEmpty {
                        SubtitleDiagnosticsView(diagnostics: document.diagnostics)
                    }
                    if isSubtitle || isMarkdown {
                        Divider()
                    }
                    if isMarkdown && !showRaw {
                        MarkdownDocumentView(markdown: document.rawText)
                    } else {
                        Text(showRaw || !document.isSynchronized
                             ? document.rawText : document.entries.map(\.text).joined(separator: "\n\n"))
                            .font(showRaw ? .system(size: 13.5).monospacedDigit() : .system(size: 14.5))
                            .lineSpacing(4)
                            .foregroundStyle(.primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
                .miniPlayerContentPadding()
            }
            .scrollIndicators(.hidden)
        }
    }

}

// MARK: - Markdown 预览排版

/// 将已解码的 Markdown 文本按块级元素排版渲染，行内样式复用 Foundation 的 Markdown 解析。
private struct MarkdownDocumentView: View {
    let markdown: String

    private var blocks: [MarkdownBlock] {
        MarkdownBlockParser.parse(markdown)
    }

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 10) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                blockView(block)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .tint(NeiroTheme.accentText)
        .textSelection(.enabled)
    }

    @ViewBuilder
    private func blockView(_ block: MarkdownBlock) -> some View {
        switch block {
        case .heading(let level, let text):
            inlineText(text)
                .font(headingFont(level))
                .foregroundStyle(NeiroTheme.textPrimary)
                .padding(.top, level <= 2 ? 6 : 2)
        case .paragraph(let text):
            inlineText(text)
                .font(.system(size: 15))
                .foregroundStyle(NeiroTheme.textPrimary)
        case .bulletListItem(let indent, let text):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("•")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(NeiroTheme.accentText)
                inlineText(text)
                    .font(.system(size: 15))
                    .foregroundStyle(NeiroTheme.textPrimary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.leading, CGFloat(min(indent, 4)) * 14)
        case .orderedListItem(let indent, let ordinal, let text):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("\(ordinal).")
                    .font(.system(size: 14, weight: .semibold).monospacedDigit())
                    .foregroundStyle(NeiroTheme.accentText)
                inlineText(text)
                    .font(.system(size: 15))
                    .foregroundStyle(NeiroTheme.textPrimary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.leading, CGFloat(min(indent, 4)) * 14)
        case .blockquote(let text):
            HStack(alignment: .top, spacing: 10) {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(NeiroTheme.accentText)
                    .frame(width: 3)
                inlineText(text)
                    .font(.system(size: 14))
                    .foregroundStyle(NeiroTheme.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, 2)
        case .codeBlock(_, let code):
            ScrollView(.horizontal, showsIndicators: false) {
                Text(code)
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundStyle(NeiroTheme.textPrimary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(10)
            .background(
                NeiroTheme.controlFill,
                in: RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous)
            )
        case .thematicBreak:
            Divider().opacity(0.35).padding(.vertical, 4)
        }
    }

    private func inlineText(_ raw: String) -> Text {
        let attributed = (try? AttributedString(
            markdown: raw,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        )) ?? AttributedString(raw)
        return Text(attributed)
    }

    private func headingFont(_ level: Int) -> Font {
        switch level {
        case 1: return .title2.weight(.bold)
        case 2: return .title3.weight(.semibold)
        case 3: return .headline.weight(.semibold)
        default: return .subheadline.weight(.semibold)
        }
    }
}

enum MarkdownBlock: Equatable {
    case heading(level: Int, text: String)
    case paragraph(String)
    case bulletListItem(indent: Int, text: String)
    case orderedListItem(indent: Int, ordinal: String, text: String)
    case blockquote(String)
    case codeBlock(language: String?, code: String)
    case thematicBreak
}

enum MarkdownBlockParser {
    static func parse(_ raw: String) -> [MarkdownBlock] {
        let normalized = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        var blocks: [MarkdownBlock] = []
        var paragraphLines: [String] = []
        var quoteLines: [String] = []
        var codeFenceMarker: Character?
        var codeLanguage: String?
        var codeLines: [String] = []

        func flushParagraph() {
            guard !paragraphLines.isEmpty else { return }
            blocks.append(.paragraph(paragraphLines.joined(separator: "\n")))
            paragraphLines.removeAll()
        }

        func flushQuote() {
            guard !quoteLines.isEmpty else { return }
            blocks.append(.blockquote(quoteLines.joined(separator: "\n")))
            quoteLines.removeAll()
        }

        for line in lines {
            let trimmedLeading = line.drop(while: { $0 == " " || $0 == "\t" })
            let trimmed = String(trimmedLeading).trimmingCharacters(in: .whitespaces)

            if let fence = codeFenceMarker {
                let closingPrefix = String(repeating: fence, count: 3)
                if trimmed.hasPrefix(closingPrefix),
                   trimmed.drop(while: { $0 == fence }).trimmingCharacters(in: .whitespaces).isEmpty {
                    blocks.append(.codeBlock(language: codeLanguage, code: codeLines.joined(separator: "\n")))
                    codeFenceMarker = nil
                    codeLanguage = nil
                    codeLines.removeAll()
                } else {
                    codeLines.append(line)
                }
                continue
            }

            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~"), let fence = trimmed.first {
                flushParagraph()
                flushQuote()
                codeFenceMarker = fence
                let lang = String(trimmed.drop(while: { $0 == fence })).trimmingCharacters(in: .whitespaces)
                codeLanguage = lang.isEmpty ? nil : lang
                codeLines.removeAll()
                continue
            }

            if trimmed.isEmpty {
                flushParagraph()
                flushQuote()
                continue
            }

            if isThematicBreak(trimmed) {
                flushParagraph()
                flushQuote()
                blocks.append(.thematicBreak)
                continue
            }

            if let heading = parseHeading(trimmed) {
                flushParagraph()
                flushQuote()
                blocks.append(.heading(level: heading.level, text: heading.text))
                continue
            }

            if trimmed.hasPrefix(">") {
                flushParagraph()
                let after = trimmed.dropFirst()
                let cleaned = after.first == " " ? String(after.dropFirst()) : String(after)
                quoteLines.append(cleaned)
                continue
            }

            flushQuote()

            let indentCount = line.prefix(while: { $0 == " " || $0 == "\t" }).count / 2
            if let bullet = parseBullet(String(trimmedLeading)) {
                flushParagraph()
                blocks.append(.bulletListItem(indent: indentCount, text: bullet))
                continue
            }

            if let ordered = parseOrdered(String(trimmedLeading)) {
                flushParagraph()
                blocks.append(.orderedListItem(indent: indentCount, ordinal: ordered.ordinal, text: ordered.text))
                continue
            }

            paragraphLines.append(line)
        }

        if codeFenceMarker != nil {
            blocks.append(.codeBlock(language: codeLanguage, code: codeLines.joined(separator: "\n")))
        }
        flushParagraph()
        flushQuote()
        return blocks
    }

    private static func isThematicBreak(_ trimmed: String) -> Bool {
        let stripped = trimmed.replacingOccurrences(of: " ", with: "")
        guard stripped.count >= 3, let first = stripped.first, "-*_".contains(first) else { return false }
        return stripped.allSatisfy { $0 == first }
    }

    private static func parseHeading(_ trimmed: String) -> (level: Int, text: String)? {
        let hashes = trimmed.prefix(while: { $0 == "#" })
        guard (1...6).contains(hashes.count) else { return nil }
        let rest = trimmed.dropFirst(hashes.count)
        guard rest.first == " " || rest.first == "\t" else { return nil }
        let content = String(rest).trimmingCharacters(in: .whitespaces)
        return content.isEmpty ? nil : (hashes.count, content)
    }

    private static func parseBullet(_ leadingTrimmed: String) -> String? {
        guard leadingTrimmed.count >= 2, let first = leadingTrimmed.first, "-*+".contains(first) else { return nil }
        let rest = leadingTrimmed.dropFirst()
        guard rest.first == " " || rest.first == "\t" else { return nil }
        return String(rest.dropFirst()).trimmingCharacters(in: .whitespaces)
    }

    private static func parseOrdered(_ leadingTrimmed: String) -> (ordinal: String, text: String)? {
        let digits = leadingTrimmed.prefix(while: \.isNumber)
        guard !digits.isEmpty else { return nil }
        let afterDigits = leadingTrimmed.dropFirst(digits.count)
        guard afterDigits.first == "." || afterDigits.first == ")" else { return nil }
        let afterPunct = afterDigits.dropFirst()
        guard afterPunct.first == " " || afterPunct.first == "\t" else { return nil }
        let content = String(afterPunct.dropFirst()).trimmingCharacters(in: .whitespaces)
        return (String(digits), content)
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
                FilePreviewErrorView(
                    title: "视频无法播放",
                    message: LocalizedStringKey(failure.message),
                    onRetry: {
                        if let onRetry { onRetry() }
                        else {
                            playbackFailure = nil
                            player = nil
                            retryID += 1
                        }
                    },
                    secondaryLinkTitle: sourcePageURL == nil ? nil : "在源站查看",
                    secondaryLinkURL: sourcePageURL,
                    diagnostics: failure.diagnostics
                )
            } else if let player, let item = player.currentItem {
                FilePreviewFramedContainer {
                    Group {
                        if isExternalSource {
                            NativeVideoPreview(player: player)
                                .id(ObjectIdentifier(player))
                        } else {
                            VideoPlayer(player: player)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .padding(12)
                }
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
                FilePreviewSkeleton(kind: .video)
            } else {
                FilePreviewErrorView(
                    title: "视频无法播放",
                    message: "视频地址不可用",
                    onRetry: nil
                )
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
            return NeiroLocalization.string("格式或清单地址不兼容")
        }
        guard let error else {
            return NeiroLocalization.string("视频播放失败，请重试")
        }
        return NetworkErrorText.message(for: error, fallback: "视频播放失败，请重试")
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
    var sourcePageURL: URL? = nil

    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                VStack(spacing: 14) {
                    Image(systemName: fileCategoryIcon)
                        .font(.system(size: 46, weight: .regular))
                        .foregroundStyle(NeiroTheme.textSecondary)

                    Text("无法在线预览此文件")
                        .font(.headline)
                        .foregroundStyle(NeiroTheme.textPrimary)
                        .multilineTextAlignment(.center)
                }

                if !metadataRows.isEmpty {
                    VStack(spacing: 0) {
                        ForEach(Array(metadataRows.enumerated()), id: \.offset) { index, row in
                            if index > 0 {
                                Divider().opacity(0.25)
                            }
                            HStack(alignment: .center, spacing: 14) {
                                Text(row.label)
                                    .font(.subheadline)
                                    .foregroundStyle(NeiroTheme.textSecondary)
                                    .fixedSize()
                                Spacer(minLength: 12)
                                Text(row.value)
                                    .font(.subheadline.monospacedDigit())
                                    .foregroundStyle(NeiroTheme.textPrimary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .frame(maxWidth: .infinity, alignment: .trailing)
                                    .textSelection(.enabled)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 11)
                        }
                    }
                    .background(NeiroTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(NeiroTheme.hairline, lineWidth: 1)
                    )
                }

                if let url = downloadURL {
                    DownloadFileActionLink(url: url)
                } else if let sourcePageURL {
                    Link("在源站查看", destination: sourcePageURL)
                        .buttonStyle(NeiroTextActionStyle(tint: nil))
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 20)
            .padding(.vertical, 32)
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var downloadURL: URL? {
        guard let raw = node.mediaDownloadUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        return SelfHostedServerStore.resolveURLString(raw, against: SelfHostedServerStore.shared.activeServer?.baseURL)
    }

    private var metadataRows: [(label: LocalizedStringKey, value: String)] {
        var rows: [(label: LocalizedStringKey, value: String)] = []
        let ext = node.fileExtension.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if !ext.isEmpty {
            rows.append(("文件格式", ext))
        }
        if let size = node.size {
            rows.append(("文件大小", formatSize(size)))
        }
        if let dur = node.duration, dur > 0 {
            rows.append(("时长", String(format: NeiroLocalization.string("%lld 秒"), Int(dur))))
        }
        if let hash = node.hash?.trimmingCharacters(in: .whitespacesAndNewlines), !hash.isEmpty {
            rows.append(("文件位置", hash))
        }
        return rows
    }

    private var fileCategoryIcon: String {
        switch node.fileExtension.lowercased() {
        case "zip", "rar", "7z", "tar", "gz", "bz2", "xz":
            return "doc.zipper"
        case "woff", "woff2", "ttf", "otf", "eot":
            return "doc"
        case "json", "xml", "yaml", "yml", "plist", "html", "htm", "css", "js":
            return "curlybraces"
        case "cue", "m3u", "m3u8":
            return "list.bullet"
        case "mp4", "m4v", "mov", "webm", "mkv", "avi", "flv", "wmv", "ts":
            return "film"
        default:
            return "doc"
        }
    }

    private func formatSize(_ bytes: Int) -> String {
        let f = Double(bytes)
        if f > 1_000_000 { return String(format: "%.1f MB", f / 1_000_000) }
        if f > 1_000 { return String(format: "%.1f KB", f / 1_000) }
        return "\(bytes) B"
    }
}

/// 纯文字无背景文件下载链接，保持操作区视觉轻量一致。
private struct DownloadFileActionLink: View {
    let url: URL

    var body: some View {
        Link("下载文件", destination: url)
            .buttonStyle(NeiroTextActionStyle(tint: nil))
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
                    FilePreviewSkeleton(kind: .pdf)
                case .loaded(let data):
                    PDFLoadedView(data: data, node: node) {
                        if let onRetry { onRetry(); return }
                        loader.reset()
                        Task { await loader.load(from: url.absoluteString, context: sourceRequestContext) }
                    }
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

    /// 加载失败时仍保留文件下载入口。
    private func pdfErrorView(_ msg: String) -> some View {
        FilePreviewErrorView(
            title: "PDF 无法加载",
            message: LocalizedStringKey(msg),
            onRetry: {
                if let onRetry { onRetry(); return }
                loader.reset()
                if let url { Task { await loader.load(from: url.absoluteString, context: sourceRequestContext) } }
            },
            secondaryLinkTitle: downloadURL == nil ? nil : "下载文件",
            secondaryLinkURL: downloadURL
        )
    }

    private var downloadURL: URL? {
        guard let raw = node.mediaDownloadUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        return SelfHostedServerStore.resolveURLString(raw, against: SelfHostedServerStore.shared.activeServer?.baseURL)
    }

    private var noUrlView: some View {
        FilePreviewErrorView(
            title: "PDF 无法加载",
            message: "预览不可用",
            onRetry: nil,
            secondaryLinkTitle: downloadURL == nil ? nil : "下载文件",
            secondaryLinkURL: downloadURL,
            systemImage: "doc.richtext"
        )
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
                FilePreviewFramedContainer {
                    PDFViewRepresentable(document: document)
                }
            } else if parseFailed {
                parseErrorView
            } else {
                FilePreviewSkeleton(kind: .pdf)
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

    /// 解析失败视图，提供纯文字无背景重试操作与下载入口。
    private var parseErrorView: some View {
        let downloadURL: URL? = {
            guard let raw = node.mediaDownloadUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty else { return nil }
            return SelfHostedServerStore.resolveURLString(raw, against: SelfHostedServerStore.shared.activeServer?.baseURL)
        }()
        return FilePreviewErrorView(
            title: "PDF 无法加载",
            message: "可点击重试或下载查看",
            onRetry: onRetry,
            secondaryLinkTitle: downloadURL == nil ? nil : "下载文件",
            secondaryLinkURL: downloadURL
        )
    }
}

/// 预览弹窗共享错误视图：短句说明、纯文字无背景并排操作与可折叠诊断卡。
private struct FilePreviewErrorView: View {
    let title: LocalizedStringKey
    let message: LocalizedStringKey?
    let onRetry: (() -> Void)?
    var secondaryLinkTitle: LocalizedStringKey? = nil
    var secondaryLinkURL: URL? = nil
    var diagnostics: String = ""
    var systemImage: String = "exclamationmark.triangle"

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: systemImage)
                .font(.system(size: 38, weight: .light))
                .foregroundStyle(NeiroTheme.textSecondary)

            VStack(spacing: 4) {
                Text(title)
                    .font(.headline)
                    .foregroundStyle(NeiroTheme.textPrimary)
                if let message {
                    Text(message)
                        .font(.subheadline)
                        .foregroundStyle(NeiroTheme.textSecondary)
                        .lineLimit(2)
                }
            }

            if onRetry != nil || (secondaryLinkTitle != nil && secondaryLinkURL != nil) {
                HStack(spacing: 24) {
                    if let onRetry {
                        Button("重试", action: onRetry)
                            .buttonStyle(NeiroTextActionStyle())
                            .accessibilityIdentifier("file-preview-retry")
                    }
                    if let secondaryTitle = secondaryLinkTitle, let url = secondaryLinkURL {
                        Link(secondaryTitle, destination: url)
                            .buttonStyle(NeiroTextActionStyle(tint: NeiroTheme.textSecondary))
                    }
                }
                .padding(.top, 2)
            }

            if !diagnostics.isEmpty {
                DisclosureGroup("错误详情") {
                    Text(diagnostics)
                        .font(.caption.monospaced())
                        .foregroundStyle(NeiroTheme.textSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 6)
                        .textSelection(.enabled)
                }
                .font(.footnote.weight(.medium))
                .foregroundStyle(NeiroTheme.textSecondary)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .neiroCardSurface(cornerRadius: 12)
                .frame(maxWidth: 320)
                .padding(.top, 4)
            }
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(NeiroTheme.background)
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
        pdfView.displayBox = .cropBox
        pdfView.pageShadowsEnabled = false
        pdfView.pageBreakMargins = UIEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        pdfView.clipsToBounds = true
        pdfView.layer.cornerRadius = 15
        pdfView.layer.cornerCurve = .continuous
        pdfView.document = document
        FilePreviewAppearance.apply(to: pdfView, colorScheme: context.environment.colorScheme)
        FilePreviewAppearance.hideScrollIndicators(in: pdfView)
        return pdfView
    }

    func updateUIView(_ uiView: PDFView, context: Context) {
        FilePreviewAppearance.apply(to: uiView, colorScheme: context.environment.colorScheme)
        FilePreviewAppearance.hideScrollIndicators(in: uiView)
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
        pdfView.backgroundColor = UIColor(NeiroTheme.surface)
            .resolvedColor(with: UITraitCollection(userInterfaceStyle: style))
    }

    /// 隐藏 PDFView 内部嵌套滚动容器的滚动条，与整页隐形滚动交互保持一致。
    @MainActor
    static func hideScrollIndicators(in rootView: UIView) {
        if let scrollView = rootView as? UIScrollView {
            scrollView.showsVerticalScrollIndicator = false
            scrollView.showsHorizontalScrollIndicator = false
        }
        for subview in rootView.subviews {
            hideScrollIndicators(in: subview)
        }
    }
}

/// 统一文件预览外框包裹容器：四周 16pt/8pt/16pt 呼吸边距 + 16pt 圆角 + 细边，与外源验证卡片一致。
private struct FilePreviewFramedContainer<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(NeiroTheme.surface)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(NeiroTheme.hairline, lineWidth: 1)
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 16)
    }
}

// MARK: - 辅助：构造媒体 URL

@MainActor
private func mediaURL(_ node: TrackNode) -> URL? {
    let baseURL = SelfHostedServerStore.shared.activeServer?.baseURL
    if let s = node.mediaStreamUrl,
       let url = SelfHostedServerStore.resolveURLString(s, against: baseURL) {
        return url
    }
    if let s = node.mediaDownloadUrl,
       let url = SelfHostedServerStore.resolveURLString(s, against: baseURL) {
        return url
    }
    return nil
}
