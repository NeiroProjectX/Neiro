import XCTest
@testable import Neiro

/// 故意不响应取消，以验证迟到的成功和失败仍然无法回填状态。
private actor LyricsDataGate {
    private var continuations: [CheckedContinuation<Data, Error>?] = []
    let started: [XCTestExpectation]

    init(started: [XCTestExpectation]) { self.started = started }

    func load(_ source: SubtitleSource) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            let index = continuations.count
            continuations.append(continuation)
            if index < started.count { started[index].fulfill() }
        }
    }

    func respond(_ index: Int, text: String, fails: Bool = false) {
        guard continuations.indices.contains(index), let continuation = continuations[index] else {
            XCTFail("字幕请求尚未到达或已完成")
            return
        }
        continuations[index] = nil
        if fails {
            continuation.resume(throwing: URLError(.badServerResponse))
        } else {
            continuation.resume(returning: Data(text.utf8))
        }
    }

    var requestCount: Int { continuations.count }
}

private actor LyricsOfflineProbe {
    private(set) var requestCount = 0
    private var offline = false
    private let data = Data("[00:01.00]Synthetic first\n[00:03.00]Synthetic second".utf8)

    func load(_ source: SubtitleSource) throws -> Data {
        requestCount += 1
        if offline { throw URLError(.notConnectedToInternet) }
        return data
    }

    func setOffline(_ value: Bool) { offline = value }
}

private final class LyricsHTTPProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        XCTAssertFalse(request.value(forHTTPHeaderField: "User-Agent")?.isEmpty ?? true)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Referer"), "https://www.asmr.one/")
        let status = request.url!.lastPathComponent == "failure.lrc" ? 503 : 200
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                                       headerFields: ["Content-Type": "text/plain"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("[00:01.00]远端字幕".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@MainActor
final class LyricsStoreTests: XCTestCase {
    private let remote = SubtitleSource.remote("https://lyrics.example/test.lrc")

    private func document(_ store: LyricsStore, key: String) throws -> SubtitleDocument {
        let value: SubtitleDocument?
        if case .loaded(let document) = store.state(for: key) { value = document } else { value = nil }
        return try XCTUnwrap(value, "预期字幕已加载，实际状态为 \(store.state(for: key))")
    }

    func testClearRejectsLateSuccessAndFailureBeforeOrAfterReplacementCompletes() async throws {
        for oldFails in [false, true] {
            for oldFinishesFirst in [false, true] {
                let started = [expectation(description: "旧字幕开始"), expectation(description: "新字幕开始")]
                let gate = LyricsDataGate(started: started)
                let store = LyricsStore(dataLoader: { try await gate.load($0) })
                let old = Task { await store.ensureLoaded(key: "track", source: remote) }
                await fulfillment(of: [started[0]], timeout: 2)
                store.clear()
                XCTAssertEqual(store.state(for: "track"), .idle)
                let current = Task { await store.ensureLoaded(key: "track", source: remote) }
                await fulfillment(of: [started[1]], timeout: 2)
                if oldFinishesFirst {
                    await gate.respond(0, text: "[00:01.00]旧", fails: oldFails)
                    await old.value
                    XCTAssertEqual(store.state(for: "track"), .loading)
                }
                await gate.respond(1, text: "[00:02.00]新")
                await current.value
                let committed = try document(store, key: "track")
                XCTAssertEqual(committed.entries.first?.text, "新")
                if !oldFinishesFirst {
                    await gate.respond(0, text: "[00:01.00]旧", fails: oldFails)
                    await old.value
                }
                XCTAssertEqual(store.state(for: "track"), .loaded(committed))
            }
        }
    }

    func testConcurrentConsumersShareRequestAndLoadedState() async throws {
        let started = expectation(description: "唯一下载开始")
        let joined = expectation(description: "第二个使用者加入")
        let gate = LyricsDataGate(started: [started])
        let store = LyricsStore(dataLoader: { try await gate.load($0) })
        let first = Task { await store.ensureLoaded(key: "track", source: remote) }
        await fulfillment(of: [started], timeout: 2)
        let second = Task {
            joined.fulfill()
            await store.ensureLoaded(key: "track", source: remote)
        }
        await fulfillment(of: [joined], timeout: 2)
        await gate.respond(0, text: "[00:01.00]共享")
        await first.value
        await second.value
        await store.ensureLoaded(key: "track", source: remote)
        let count = await gate.requestCount
        XCTAssertEqual(count, 1)
        XCTAssertEqual(try document(store, key: "track").entries.first?.text, "共享")
    }

    func testCancellingOneConsumerKeepsAnotherConsumersSharedRequest() async throws {
        let started = expectation(description: "下载开始")
        let joined = expectation(description: "保留的使用者加入")
        let gate = LyricsDataGate(started: [started])
        let store = LyricsStore(dataLoader: { try await gate.load($0) })
        let first = Task { await store.ensureLoaded(key: "track", source: remote) }
        await fulfillment(of: [started], timeout: 2)
        let remaining = Task {
            joined.fulfill()
            await store.ensureLoaded(key: "track", source: remote)
        }
        await fulfillment(of: [joined], timeout: 2)
        first.cancel()
        await gate.respond(0, text: "[00:01.00]仍然需要")
        await first.value
        await remaining.value
        XCTAssertEqual(try document(store, key: "track").entries.first?.text, "仍然需要")
    }

    func testCancellingLastConsumerPreventsLateResultFromBecomingCached() async {
        let started = expectation(description: "下载开始")
        let gate = LyricsDataGate(started: [started])
        let store = LyricsStore(dataLoader: { try await gate.load($0) })
        let consumer = Task { await store.ensureLoaded(key: "track", source: remote) }
        await fulfillment(of: [started], timeout: 2)
        consumer.cancel()
        await gate.respond(0, text: "[00:01.00]过期")
        await consumer.value
        XCTAssertEqual(store.state(for: "track"), .idle)
    }

    func testReusedKeyCannotLetPreviousAssetOverwriteCurrentDocument() async throws {
        let started = [expectation(description: "版本一开始"), expectation(description: "版本二开始")]
        let gate = LyricsDataGate(started: started)
        let store = LyricsStore(dataLoader: { try await gate.load($0) })
        let file = URL(fileURLWithPath: "/subtitle/asset.lrc")
        let firstSource = SubtitleSource.local(assetID: SubtitleContentHash.string(Data("[00:01.00]旧版本".utf8)),
                                              fileURL: file, revision: 1)
        let nextSource = SubtitleSource.local(assetID: SubtitleContentHash.string(Data("[00:02.00]新版本".utf8)),
                                             fileURL: file, revision: 2)
        let old = Task { await store.ensureLoaded(key: "same-key", source: firstSource) }
        await fulfillment(of: [started[0]], timeout: 2)
        let current = Task { await store.ensureLoaded(key: "same-key", source: nextSource) }
        await fulfillment(of: [started[1]], timeout: 2)
        await gate.respond(1, text: "[00:02.00]新版本")
        await current.value
        await gate.respond(0, text: "[00:01.00]旧版本")
        await old.value
        XCTAssertEqual(try document(store, key: "same-key").entries.first?.text, "新版本")
    }

    func testExplicitEncodingRetriesFailureAndCacheKeyUsesContentIdentity() async throws {
        let automatic = SubtitleSource.remote("https://lyrics.example/readme.txt")
        let selected = SubtitleSource.remote("https://lyrics.example/readme.txt", encoding: .shiftJIS)
        let store = LyricsStore(dataLoader: { _ in Data([0x82, 0xA0]) })
        await store.ensureLoaded(key: "same-key", source: automatic)
        guard case .failed(let message) = store.state(for: "same-key") else {
            return XCTFail("未指定旧编码时必须显示可操作的失败状态")
        }
        XCTAssertEqual(message, NeiroLocalization.string("字幕不是有效 UTF-8 且没有 BOM，请手动选择 GB18030、Shift-JIS 或 UTF-16 编码。"))
        await store.ensureLoaded(key: "same-key", source: selected)
        let decoded = try document(store, key: "same-key")
        XCTAssertEqual(decoded.rawText, "あ")
        XCTAssertFalse(decoded.isSynchronized)
        XCTAssertNotEqual(LyricsStore.makeKey(trackId: "track", source: automatic),
                          LyricsStore.makeKey(trackId: "track", source: selected))
        let file = URL(fileURLWithPath: "/subtitle/asset.lrc")
        XCTAssertEqual(
            LyricsStore.makeKey(trackId: "track", source: .local(assetID: "asset", fileURL: file, revision: 1)),
            LyricsStore.makeKey(trackId: "track", source: .local(assetID: "asset", fileURL: file, revision: 2)))
        XCTAssertNotEqual(
            LyricsStore.makeKey(trackId: "track", source: .local(assetID: "asset", fileURL: file, revision: 1)),
            LyricsStore.makeKey(trackId: "track", source: .local(assetID: "asset", fileURL: file, revision: 1, encoding: .utf8)))
        XCTAssertNotEqual(
            LyricsStore.makeKey(trackId: "track", source: .local(assetID: "asset", fileURL: file, revision: 1)),
            LyricsStore.makeKey(trackId: "track", source: .local(
                assetID: "asset", fileURL: file.deletingPathExtension().appendingPathExtension("txt"), revision: 1)))
        XCTAssertNotEqual(LyricsStore.makeKey(trackId: "track", source: nil),
                          LyricsStore.makeKey(trackId: "track", source: automatic))
    }

    func testLocalFileUsesTheSharedParser() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".srt")
        defer { try? FileManager.default.removeItem(at: file) }
        let text = "2\n00:00:03,000 --> 00:00:04,000\n后\n\n1\n00:00:01,000 --> 00:00:02,000\n前"
        let bytes = Data(text.utf8)
        try bytes.write(to: file)
        let source = SubtitleSource.local(assetID: SubtitleContentHash.string(bytes), fileURL: file, revision: 1)
        let store = LyricsStore()
        let key = LyricsStore.makeKey(trackId: "track", source: source)
        await store.ensureLoaded(key: key, source: source)
        let loaded = try document(store, key: key)
        XCTAssertEqual(loaded.rawText, text)
        XCTAssertEqual(loaded.entries.map(\.text), ["前", "后"])
        let changed = Data(text.replacingOccurrences(of: "前", with: "坏").utf8)
        XCTAssertEqual(changed.count, bytes.count)
        try changed.write(to: file)
        store.clear()
        await store.ensureLoaded(key: key, source: source)
        guard case .failed(let message) = store.state(for: key) else {
            return XCTFail("同长度的本地文件损坏不能作为合法字幕加载")
        }
        XCTAssertEqual(message, NeiroLocalization.string("本地字幕内容与导入记录不一致，请重新导入来源压缩包。"))
    }

    func testRemoteCompatibilityPathPreservesHTTPFailureDetails() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LyricsHTTPProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let store = LyricsStore(dataLoader: { try await SubtitleDataLoader.load($0, session: session) })
        let url = "https://lyrics.example/success.lrc"
        let key = LyricsStore.makeKey(trackId: "track", url: url)
        XCTAssertEqual(key, LyricsStore.makeKey(trackId: "track", source: .remote(url)))
        await store.ensureLoaded(key: key, url: url)
        XCTAssertEqual(try document(store, key: key).entries.first?.text, "远端字幕")
        await store.ensureLoaded(key: "failure", source: .remote("https://lyrics.example/failure.lrc"))
        guard case .failed(let message) = store.state(for: "failure") else {
            return XCTFail("HTTP 503 不能被解析成字幕成功结果")
        }
        XCTAssertTrue(message.contains("503"))
        await store.ensureLoaded(key: "empty", url: "")
        XCTAssertEqual(store.state(for: "empty"), .idle)
    }

    func testImportedSubtitlePlaysAcrossFormatsAndKeepsExplicitSelections() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SubtitlePlayback-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (library, assetID) = try await importedLibrary(in: root)
        let store = LyricsStore()
        for format in ["mp3", "wav", "flac"] {
            let context = SubtitleTrackContext(workID: 42, sourceID: "RJ123456",
                relativePath: [format.uppercased(), "CD1", "SE", "01.\(format)"], trackHash: format, duration: 8)
            let track = AudioTrack(id: format, title: "01.\(format)", streamUrl: "https://audio.example/\(format)",
                                   lyricUrl: "https://lyrics.example/remote.lrc", workId: 42,
                                   mediaRoute: .asmrOne, subtitleContext: context)
            try library.setOffset(0.5, for: context)
            let request = SubtitlePlaybackRequest(track: track, library: library)
            let source = try XCTUnwrap(request.source)
            guard case .local(let selectedID, _, _, _) = source else {
                return XCTFail("\(format) 应自动使用已导入字幕，而不是落回在线字幕")
            }
            XCTAssertEqual(selectedID, assetID)
            let unavailableStates: [LyricsStore.State] = [.idle, .loading, .failed("failure"), .loaded(.empty)]
            for state in unavailableStates {
                XCTAssertNil(request.readableDocument(from: state))
            }
            await store.ensureLoaded(key: request.key, source: source)
            let state = store.state(for: request.key)
            XCTAssertNotNil(request.readableDocument(from: state))
            let document = try XCTUnwrap(request.document(from: state))
            XCTAssertNil(document.index(at: 1.49))
            XCTAssertEqual(document.index(at: 1.5), 0)
            XCTAssertEqual(document.index(at: 3.5), 1)
            XCTAssertEqual(document.index(at: 1.5), 0, "回跳应立即恢复对应字幕行")

            let plain = SubtitleDocument(entries: [], rawText: "Synthetic plain text", isSynchronized: false)
            XCTAssertNotNil(request.readableDocument(from: .loaded(plain)))
            XCTAssertNil(request.document(from: .loaded(plain)))
            XCTAssertNil(request.readableDocument(from: .loaded(
                SubtitleDocument(entries: [], rawText: " \n\t", isSynchronized: false))))

            try library.setSelection(.remote, for: context)
            XCTAssertEqual(SubtitlePlaybackRequest(track: track, library: library).source,
                           .remote("https://lyrics.example/remote.lrc"))
            try library.setSelection(.asset(assetID), for: context)
            guard case .local? = SubtitlePlaybackRequest(track: track, library: library).source else {
                return XCTFail("手动选择本地字幕必须保留")
            }
            try library.setSelection(.disabled, for: context)
            let disabled = SubtitlePlaybackRequest(track: track, library: library)
            XCTAssertNil(disabled.source)
            XCTAssertNil(disabled.readableDocument(from: state), "关闭后不能沿用旧文档启用按钮")
            try library.setSelection(.automatic, for: context)
            XCTAssertNotNil(SubtitlePlaybackRequest(track: track, library: library).source)
        }
    }

    func testOfflineOffsetChangesReuseRawDocumentAndStillChangePresentationIdentity() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("SubtitleOffset-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = SubtitleLibraryStore(directory: directory)
        let context = SubtitleTrackContext(workID: 42, sourceID: "RJ123456",
            relativePath: ["01.mp3"], trackHash: "42/1", duration: 10)
        let track = AudioTrack(id: "42/1", title: "01.mp3", streamUrl: "https://audio.example/one",
                               lyricUrl: "https://lyrics.example/one.lrc", mediaRoute: .asmrOne, subtitleContext: context)
        let probe = LyricsOfflineProbe()
        let store = LyricsStore(dataLoader: { try await probe.load($0) })
        let original = SubtitlePlaybackRequest(track: track, library: library)
        await store.ensureLoaded(key: original.key, source: try XCTUnwrap(original.source))
        let raw = try document(store, key: original.key)
        await probe.setOffline(true)

        try library.setOffset(0.5, for: context)
        let shifted = SubtitlePlaybackRequest(track: track, library: library)
        XCTAssertEqual(shifted.key, original.key)
        XCTAssertNotEqual(shifted.presentationKey, original.presentationKey)
        await store.ensureLoaded(key: shifted.key, source: try XCTUnwrap(shifted.source))
        XCTAssertEqual(shifted.document(from: store.state(for: shifted.key))?.entries.map(\.start), [1.5, 3.5])
        XCTAssertEqual(shifted.document(from: .loaded(raw))?.entries.map(\.start), [1.5, 3.5])
        XCTAssertEqual(try document(store, key: original.key).entries.map(\.start), [1, 3])

        try library.registerVerifiedWork(.init(workID: 99, sourceID: "RJ234567", title: "Unrelated work"))
        let unrelatedChange = SubtitlePlaybackRequest(track: track, library: library)
        XCTAssertEqual(unrelatedChange.key, shifted.key)
        XCTAssertEqual(unrelatedChange.presentationKey, shifted.presentationKey)
        await store.ensureLoaded(key: unrelatedChange.key, source: try XCTUnwrap(unrelatedChange.source))
        let offlineCount = await probe.requestCount
        XCTAssertEqual(offlineCount, 1, "偏移和无关入库变化不能再请求在线字幕")

        await probe.setOffline(false)
        try library.setRemoteEncoding(.utf8, for: context)
        let recoded = SubtitlePlaybackRequest(track: track, library: library)
        XCTAssertNotEqual(recoded.key, shifted.key)
        await store.ensureLoaded(key: recoded.key, source: try XCTUnwrap(recoded.source))
        let replaced = SubtitlePlaybackRequest(track: track.withLyricUrl("https://lyrics.example/two.lrc"), library: library)
        XCTAssertNotEqual(replaced.key, recoded.key)
        XCTAssertEqual(replaced.offset, 0.5, "更新在线字幕地址不能丢失曲目绑定的时间偏移")
        await store.ensureLoaded(key: replaced.key, source: try XCTUnwrap(replaced.source))
        XCTAssertEqual(replaced.document(from: store.state(for: replaced.key))?.entries.map(\.start), [1.5, 3.5])
        let finalCount = await probe.requestCount
        XCTAssertEqual(finalCount, 3, "真实编码或来源变化仍须加载")
    }

    func testLocalContentIdentitySurvivesOffsetButSelectedRemovalDisablesTheDocument() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SubtitleLocalCache-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (library, assetID) = try await importedLibrary(in: root)
        let context = SubtitleTrackContext(workID: 42, sourceID: "RJ123456",
            relativePath: ["MP3", "CD1", "SE", "01.mp3"], trackHash: "42/1", duration: 10)
        let track = AudioTrack(id: "42/1", title: "01.mp3", streamUrl: "https://audio.example/one",
                               mediaRoute: .asmrOne, subtitleContext: context)
        try library.setSelection(.asset(assetID), for: context)
        let original = SubtitlePlaybackRequest(track: track, library: library)
        let store = LyricsStore()
        await store.ensureLoaded(key: original.key, source: try XCTUnwrap(original.source))
        try library.setOffset(0.25, for: context)
        let shifted = SubtitlePlaybackRequest(track: track, library: library)
        XCTAssertEqual(shifted.key, original.key)
        XCTAssertNotEqual(shifted.presentationKey, original.presentationKey)
        XCTAssertNotNil(shifted.readableDocument(from: store.state(for: shifted.key)))
        let refreshed = SubtitlePlaybackRequest(
            track: track.withLyricUrl("https://lyrics.example/refreshed.lrc"), library: library)
        XCTAssertEqual(refreshed.presentationKey, shifted.presentationKey,
                       "替换远程字幕地址仍须保留用户已选择的本地字幕和偏移")
        try await library.setEncoding(.gb18030, assetID: assetID)
        let recoded = SubtitlePlaybackRequest(track: track, library: library)
        XCTAssertNotEqual(recoded.key, shifted.key)
        XCTAssertEqual(store.state(for: recoded.key), .idle)
        await store.ensureLoaded(key: recoded.key, source: try XCTUnwrap(recoded.source))
        let cached = store.state(for: recoded.key)
        XCTAssertNotNil(recoded.readableDocument(from: cached))
        try library.removeAssets(ids: [assetID])
        let removed = SubtitlePlaybackRequest(track: track, library: library)
        XCTAssertNil(removed.source)
        XCTAssertNotEqual(removed.presentationKey, recoded.presentationKey)
        XCTAssertNil(removed.readableDocument(from: cached))
    }

    private func importedLibrary(in root: URL) async throws -> (SubtitleLibraryStore, String) {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let data = Data("[00:01.00]Synthetic first cue\n[00:03.00]Synthetic second cue".utf8)
        let assetID = SubtitleContentHash.string(data)
        let importer = SubtitleImportService { _, destination, _, _ in
            let path = "MP3/CD1/SE/01.mp3.lrc"
            let file = destination.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file)
            return SubtitleArchiveExtraction(entries: [
                SubtitleArchiveEntry(relativePath: path, fileURL: file, byteCount: Int64(data.count))
            ], diagnostics: [])
        }
        let library = SubtitleLibraryStore(directory: root.appendingPathComponent("Library"), importService: importer)
        try library.registerVerifiedWork(.init(workID: 42, sourceID: "RJ123456", title: "Synthetic work"))
        let archive = root.appendingPathComponent("RJ123456.zip")
        try Data("Synthetic archive reader input".utf8).write(to: archive)
        _ = try await library.importArchive(url: archive)
        return (library, assetID)
    }

    func testSourceKindsRejectTheWrongURLScheme() async {
        let store = LyricsStore()
        await store.ensureLoaded(key: "remote-file", source: .remote("file:///tmp/subtitle.lrc"))
        await store.ensureLoaded(key: "local-http", source: .local(
            assetID: "asset", fileURL: URL(string: "https://lyrics.example/test.lrc")!, revision: 1))
        for key in ["remote-file", "local-http"] {
            guard case .failed = store.state(for: key) else {
                XCTFail("\(key) 应拒绝来源类型不匹配的 URL")
                continue
            }
        }
    }
}
