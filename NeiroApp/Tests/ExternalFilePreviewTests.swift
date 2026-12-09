import SwiftUI
import UIKit
import Vision
import XCTest
@testable import Neiro

@MainActor
final class ExternalFilePreviewTests: XCTestCase {
    func testHLSFailurePreservesUnderlyingErrorAndRedactsSignedResourceAddresses() {
        let cause = NSError(domain: NSURLErrorDomain, code: URLError.resourceUnavailable.rawValue,
                            userInfo: [NSLocalizedDescriptionKey: "无可用资源"])
        let error = NSError(domain: "AVFoundationErrorDomain", code: -11800,
                            userInfo: [NSUnderlyingErrorKey: cause])
        let failure = VideoPreviewFailure(error: error, isExternalHLS: true,
            comments: ["Unable to load https://media.example.test/segment.ts?sign=private-signature"])
        XCTAssertEqual(failure.message, NeiroLocalization.string("格式或清单地址不兼容"))
        XCTAssertTrue(failure.error === error)
        XCTAssertTrue(failure.diagnostics.contains("AVFoundationErrorDomain (-11800)"))
        XCTAssertTrue(failure.diagnostics.contains("NSURLErrorDomain (-1008)"))
        XCTAssertFalse(failure.diagnostics.contains("private-signature"))
        XCTAssertFalse(failure.diagnostics.contains("media.example.test"))
    }

    func testNonHLSFailureKeepsTheOriginalLocalizedReason() {
        let error = URLError(.networkConnectionLost)
        XCTAssertEqual(VideoPreviewFailure(error: error, isExternalHLS: false).message,
                       NeiroLocalization.string("网络连接中断，请重试"))
    }

    func testHostedResolverFailureRetriesAndRendersTheResolvedAttachment() async throws {
        let state = FilePreviewMediaState()
        let resolver = PreviewManualResolver()
        defer { resolver.cancelOutstanding() }
        let node = try attachment(key: "RESOLVEDATTACHMENT")
        let view = FilePreviewView(node: node, api: AsmrAPI(),
                                   resolveMedia: { try await resolver.resolve() }, mediaState: state)
        try await withWindow(view) { _, window in
            try await waitUntil("预览没有启动来源解析") { resolver.requestCount == 1 }
            let expectedError = ExternalSourceError.malformedResponse(endpoint: "PREVIEWFAILURE", field: "DETAIL")
            try resolver.complete(0, with: .failure(expectedError))
            try await waitUntil("来源错误没有进入可重试状态") {
                if case .failed = state.phase { return true }
                return false
            }
            try await assertRenderedText("PREVIEWFAILURE", in: window)
            state.retry()
            if case .loading = state.phase {} else { XCTFail("重试必须立即移除旧预览内容") }
            try await waitUntil("真实视图 task 未响应重试") { resolver.requestCount == 2 }
            let resolved = try media(path: "renewed.bin")
            try resolver.complete(1, with: .success(resolved))
            try await waitUntil("重试后没有加载附件") {
                if case .loaded = state.phase { return true }
                return false
            }
            guard case .loaded(let loaded, let context) = state.phase else {
                return XCTFail("缺少解析后的附件")
            }
            XCTAssertEqual(loaded.mediaStreamUrl, resolved.url.absoluteString)
            XCTAssertEqual(loaded.mediaDownloadUrl, resolved.url.absoluteString)
            XCTAssertEqual(loaded.sourceTrackMount, node.sourceTrackMount)
            var request = URLRequest(url: resolved.url)
            context.apply(to: &request)
            XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), resolved.userAgent)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Referer"), "https://preview-source.example.test/")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Source-Token"), "fixture")
            XCTAssertNotEqual(request.value(forHTTPHeaderField: "Referer"), AudioPlayerService.asmrOneReferer)
            try await assertRenderedText("RESOLVEDATTACHMENT", in: window)
        }
    }

    func testHostedNodeChangeRejectsTheCancelledPreviousResolution() async throws {
        let state = FilePreviewMediaState()
        let resolver = PreviewManualResolver()
        defer { resolver.cancelOutstanding() }
        let api = AsmrAPI()
        let first = try attachment(key: "OLDATTACHMENT")
        let second = try attachment(key: "CURRENTATTACHMENT")
        let view = FilePreviewView(node: first, api: api,
                                   resolveMedia: { try await resolver.resolve() }, mediaState: state)
        try await withWindow(view) { host, window in
            try await waitUntil("首个附件未开始解析") { resolver.requestCount == 1 }
            host.rootView = FilePreviewView(node: second, api: api,
                                            resolveMedia: { try await resolver.resolve() }, mediaState: state)
            try await waitUntil("换文件未取消旧 task 或启动新 task") {
                resolver.requestCount == 2 && resolver.cancelled.contains(0)
            }
            let current = try media(path: "current.bin")
            try resolver.complete(1, with: .success(current))
            try await waitUntil("新附件未加载") {
                if case .loaded(let node, _) = state.phase { return node.id == second.id }
                return false
            }
            try resolver.complete(0, with: .success(try media(path: "late.bin")))
            try await waitUntil("被取消的测试请求没有返回") { resolver.returned.contains(0) }
            try await assertRenderedText("CURRENTATTACHMENT", in: window)
            guard case .loaded(let loaded, _) = state.phase else {
                return XCTFail("旧请求改变了新附件状态")
            }
            XCTAssertEqual(loaded.id, second.id)
            XCTAssertEqual(loaded.mediaStreamUrl, current.url.absoluteString)
        }
    }

    func testHostedExternalPreviewRejectsAnInsecureMediaAddress() async throws {
        let state = FilePreviewMediaState()
        let invalid = ResolvedExternalMedia(
            url: try XCTUnwrap(URL(string: "http://preview-media.example.test/file.bin")),
            headers: [:], userAgent: "PreviewFixture", kind: .file,
            supportsByteRangeCache: false, supportsAudioEffects: false, expiresAt: nil)
        let view = FilePreviewView(node: try attachment(key: "INSECURE"),
                                   api: AsmrAPI(), resolveMedia: { invalid }, mediaState: state)
        try await withWindow(view) { _, _ in
            try await waitUntil("不安全地址没有被拒绝") {
                if case .failed = state.phase { return true }
                return false
            }
            guard case .failed(let message) = state.phase else { return XCTFail("缺少地址错误") }
            // 失败文案已按当前语言解析，期望值必须走同一条语言表链路，不能取原始中文键。
            XCTAssertEqual(message, NeiroLocalization.string(ExternalSourceError.unsupportedMedia.localizedDescription))
        }
    }

    func testHostedOfficialPreviewWithoutResolverKeepsTheExistingContentPath() async throws {
        let state = FilePreviewMediaState()
        let node = try TrackNode(type: .other, title: "PRIMARY.bin", hash: "PRIMARYATTACHMENT",
                                 mediaDownloadUrl: "https://official.example.test/file.bin")
        let view = FilePreviewView(node: node, api: AsmrAPI(), mediaState: state)
        try await withWindow(view) { _, window in
            try await assertRenderedText("PRIMARYATTACHMENT", in: window)
            if case .idle = state.phase {} else { XCTFail("官方附件不应进入外源解析状态") }
        }
    }

    func testTrackNodeFileStyleStripsKnownExtensionsAndSharesMainSiteColors() throws {
        let mp4 = try TrackNode(type: .video, title: "[PV] 演示片段.mp4", hash: "v1")
        let txt = try TrackNode(type: .text, title: "readme.txt", hash: "t1")
        let md = try TrackNode(type: .other, title: "说明文档.md", hash: "m1")
        let jpg = try TrackNode(type: .image, title: "壁纸 1.jpg", hash: "i1")
        let compound = try TrackNode(type: .text, title: "Track01.wav.vtt", hash: "s1")
        let folder = try TrackNode(type: .folder, title: "Vol.1", hash: "f1")

        XCTAssertEqual(TrackNodeFileStyle.displayTitle(for: mp4), "[PV] 演示片段")
        XCTAssertEqual(TrackNodeFileStyle.displayTitle(for: txt), "readme")
        XCTAssertEqual(TrackNodeFileStyle.displayTitle(for: md), "说明文档")
        XCTAssertEqual(TrackNodeFileStyle.displayTitle(for: jpg), "壁纸 1")
        XCTAssertEqual(TrackNodeFileStyle.displayTitle(for: compound), "Track01")
        XCTAssertEqual(TrackNodeFileStyle.displayTitle(for: folder), "Vol.1")
        XCTAssertTrue(md.isTextFile, "Markdown 扩展名应视为可文本预览节点")
        XCTAssertEqual(TrackNodeFileStyle.iconName(for: md), "doc.text")
        XCTAssertNotEqual(
            TrackNodeFileStyle.iconColor(for: mp4, colorScheme: .dark),
            NeiroTheme.textSecondary
        )
        XCTAssertNotEqual(
            TrackNodeFileStyle.iconColor(for: jpg, colorScheme: .dark),
            TrackNodeFileStyle.iconColor(for: txt, colorScheme: .dark)
        )
    }

    func testMarkdownBlockParserHandlesHeadingsListsQuotesAndCodeBlocks() {
        let sample = """
        # 主标题

        包含 **加粗** 与 `code` 的段落。

        - 项目一
        2. 第二步
        > 引用内容

        ```swift
        let x = 1
        ```

        ---
        """
        let blocks = MarkdownBlockParser.parse(sample)
        XCTAssertEqual(blocks, [
            .heading(level: 1, text: "主标题"),
            .paragraph("包含 **加粗** 与 `code` 的段落。"),
            .bulletListItem(indent: 0, text: "项目一"),
            .orderedListItem(indent: 0, ordinal: "2", text: "第二步"),
            .blockquote("引用内容"),
            .codeBlock(language: "swift", code: "let x = 1"),
            .thematicBreak,
        ])
    }

    private func attachment(key: String) throws -> TrackNode {
        try TrackNode(type: .other, title: "ATTACHMENT.bin", hash: key,
                      sourceTrackMount: SourceTrackMount(rawTrackKey: key))
    }

    private func media(path: String) throws -> ResolvedExternalMedia {
        ResolvedExternalMedia(
            url: try XCTUnwrap(URL(string: "https://preview-media.example.test/\(path)")),
            headers: ["Referer": "https://preview-source.example.test/", "X-Source-Token": "fixture"],
            userAgent: "PreviewFixture/1", kind: .file,
            supportsByteRangeCache: false, supportsAudioEffects: false, expiresAt: nil)
    }

    private func withWindow(_ content: FilePreviewView,
                            body: (PreviewHostingController<FilePreviewView>, UIWindow) async throws -> Void) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let previousKeyWindow = scene.windows.first { $0.isKeyWindow }
        let host = PreviewHostingController(rootView: content)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 640)
        window.overrideUserInterfaceStyle = .light
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.frame = window.bounds
        host.view.backgroundColor = .white
        defer {
            host.view.endEditing(true)
            if host.didAppear && !host.didDisappear {
                host.beginAppearanceTransition(false, animated: false)
                host.endAppearanceTransition()
            }
            window.isHidden = true
            window.rootViewController = nil
            previousKeyWindow?.makeKey()
        }
        try await waitUntil("预览宿主未完成出现") { host.didAppear && host.view.window === window }
        try await body(host, window)
    }

    private func waitUntil(_ message: String, condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard condition() else {
            XCTFail(message)
            throw PreviewTestError.timeout
        }
    }

    private func assertRenderedText(_ expected: String, in window: UIWindow) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        var lastText = ""
        var lastImage: UIImage?
        while ContinuousClock.now < deadline {
            window.layoutIfNeeded()
            var complete = false
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                complete = window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            lastImage = image
            if complete {
                let data = try XCTUnwrap(image.pngData())
                lastText = try await Task.detached {
                    let request = VNRecognizeTextRequest()
                    request.recognitionLevel = .accurate
                    request.recognitionLanguages = ["en-US"]
                    request.usesLanguageCorrection = false
                    try VNImageRequestHandler(data: data, options: [:]).perform([request])
                    return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
                        .joined().uppercased().filter { $0.isLetter || $0.isNumber }
                }.value
                if lastText.contains(expected) { return }
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        if let lastImage {
            let attachment = XCTAttachment(image: lastImage)
            attachment.name = "external-file-preview-last-frame"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        XCTFail("预览未实际绘制 \(expected)，识别结果：\(lastText)")
        throw PreviewTestError.timeout
    }
}

@MainActor
private final class PreviewManualResolver {
    private(set) var requestCount = 0
    private(set) var cancelled: Set<Int> = []
    private(set) var returned: Set<Int> = []
    private var pending: [Int: CheckedContinuation<ResolvedExternalMedia, Error>] = [:]

    func resolve() async throws -> ResolvedExternalMedia {
        let index = requestCount
        requestCount += 1
        defer { returned.insert(index) }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending[index] = continuation
            }
        } onCancel: { [weak self] in
            Task { @MainActor in
                self?.cancelled.insert(index)
            }
        }
    }

    func complete(_ index: Int, with result: Result<ResolvedExternalMedia, Error>) throws {
        guard let continuation = pending.removeValue(forKey: index) else {
            throw PreviewTestError.missingRequest
        }
        continuation.resume(with: result)
    }

    func cancelOutstanding() {
        let remaining = Array(pending.values)
        pending.removeAll()
        remaining.forEach { $0.resume(throwing: CancellationError()) }
    }
}

private final class PreviewHostingController<Content: View>: UIHostingController<Content> {
    private(set) var didAppear = false
    private(set) var didDisappear = false

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        didAppear = true
        didDisappear = false
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        didDisappear = true
    }
}

private enum PreviewTestError: LocalizedError {
    case timeout, missingRequest

    var errorDescription: String? {
        switch self {
        case .timeout: return "Preview fixture timed out"
        case .missingRequest: return "Missing preview fixture request"
        }
    }
}
