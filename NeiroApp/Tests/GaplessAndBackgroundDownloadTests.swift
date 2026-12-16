import AVFoundation
import Foundation
import XCTest
@testable import Neiro

/// 无缝连播预载、音效预装配、持久化写入代次及真后台离线下载队列单元测试。
@MainActor
final class GaplessAndBackgroundDownloadTests: XCTestCase {

    private var tempRoots: [URL] = []

    override func tearDown() {
        let fm = FileManager.default
        for root in tempRoots { try? fm.removeItem(at: root) }
        tempRoots.removeAll()
        super.tearDown()
    }

    private func makeTempDir() throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("NeiroGaplessBgTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempRoots.append(dir)
        return dir
    }

    private func loadStereoTrack() async throws -> (AVPlayerItem, AVAssetTrack) {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "test_stereo", withExtension: "wav"))
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let track = try XCTUnwrap(tracks.first)
        return (AVPlayerItem(asset: asset), track)
    }

    // MARK: - 1. 共享代次门控与音效待机预装配 (B3-04 & Seamless Tap)

    func testResourceGenerationGateAllowsStandbyUntilAdvance() {
        let gate = AudioResourceGenerationGate(initialValue: 3)
        XCTAssertTrue(gate.isCurrent(3))
        XCTAssertFalse(gate.isCurrent(4))

        gate.setStandby(4)
        XCTAssertTrue(gate.isCurrent(3))
        XCTAssertTrue(gate.isCurrent(4))
        XCTAssertFalse(gate.isCurrent(2))

        gate.advance(to: 4)
        XCTAssertFalse(gate.isCurrent(3))
        XCTAssertTrue(gate.isCurrent(4))

        gate.setStandby(5)
        gate.setStandby(nil)
        XCTAssertFalse(gate.isCurrent(5))
        XCTAssertTrue(gate.isCurrent(4))
    }

    func testEffectGraphStandbyAttachmentDoesNotMutateDisplayedStateUntilPromoted() async throws {
        let (currentItem, currentTrack) = try await loadStereoTrack()
        let (standbyItem, standbyTrack) = try await loadStereoTrack()
        let graph = AudioEffectGraph()
        defer { graph.retireAllAttachments() }

        try graph.attach(to: currentItem, track: currentTrack)
        XCTAssertEqual(graph.availability, .attached)

        // 预装配待机轨不得覆盖当前播放轨的可用状态，也不得提前接管展示焦点的清除。
        try graph.prepareStandbyAttachment(for: standbyItem, track: standbyTrack)
        XCTAssertNotNil(standbyItem.audioMix)
        XCTAssertEqual(graph.availability, .attached)

        graph.retireAttachment(for: currentItem)
        XCTAssertEqual(graph.availability, .idle)

        let promoted = graph.promoteAttachment(for: standbyItem)
        XCTAssertTrue(promoted)
        XCTAssertEqual(graph.availability, .attached)
    }

    // MARK: - 2. 持久化写入代次与零拷贝落盘 (Disk Epoch + Zero-Copy Ingest)

    func testWriteEpochPersistsAcrossRestartAndRejectsStaleDownloadCommit() throws {
        let root = try makeTempDir()
        let audioDir = root.appendingPathComponent("audio", isDirectory: true)
        let firstCache = AudioDiskCache.makeForTesting(rootURL: audioDir, availabilityProvider: { 1_000_000_000 })
        let capturedEpoch = firstCache.currentWriteEpoch()

        _ = try firstCache.clearAllCoordinated()
        let nextEpoch = firstCache.currentWriteEpoch()
        XCTAssertEqual(nextEpoch, capturedEpoch + 1)

        // 模拟杀进程重建 AudioDiskCache 后，仍能读回持久化的写入代次并拒绝旧代次任务提交。
        let relaunchedCache = AudioDiskCache.makeForTesting(rootURL: audioDir, availabilityProvider: { 1_000_000_000 })
        XCTAssertEqual(relaunchedCache.currentWriteEpoch(), nextEpoch)

        let downloadedFile = root.appendingPathComponent("temp_download.mp3")
        let payload = Data(repeating: 0x3A, count: 4096)
        try payload.write(to: downloadedFile)

        let key = try XCTUnwrap(AudioCacheKey(workId: 8801, hash: "8801/track1"))
        XCTAssertThrowsError(
            try relaunchedCache.commitDownloadedFile(
                key: key,
                sourceFileURL: downloadedFile,
                contentLength: Int64(payload.count),
                expectedEpoch: capturedEpoch,
                isUserRetained: true
            )
        ) { error in
            XCTAssertEqual(error as? AudioDiskCacheError, .staleEpoch)
        }

        // 当前代次校验通过后应原子搬移文件并落盘完整清单。
        try relaunchedCache.commitDownloadedFile(
            key: key,
            sourceFileURL: downloadedFile,
            contentLength: Int64(payload.count),
            expectedEpoch: nextEpoch,
            isUserRetained: true
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: downloadedFile.path))
        let manifest = try XCTUnwrap(try relaunchedCache.manifest(for: key))
        XCTAssertTrue(manifest.isFullyCached)
        XCTAssertTrue(manifest.isUserRetained)
        let range = try XCTUnwrap(ByteRange(lower: 0, upper: Int64(payload.count) - 1))
        XCTAssertEqual(try relaunchedCache.cachedData(for: key, range: range), payload)
    }

    // MARK: - 3. 进度账本清理 B1-10 与恢复 (AudioCacheProgressStore)

    func testCleanupUnfinishedDrainsActiveWorkIDWhenBatchContainsReadyTrack() throws {
        let store = AudioCacheProgressStore.shared
        let workID = 901_001
        let readyKey = try XCTUnwrap(AudioCacheKey(workId: workID, hash: "\(workID)/1"))
        let pendingKey = try XCTUnwrap(AudioCacheKey(workId: workID, hash: "\(workID)/2"))
        defer { store.remove(keys: [readyKey, pendingKey]) }

        store.enqueue(keys: [readyKey, pendingKey], workID: workID)
        store.finish(key: readyKey, workID: workID, complete: true)
        XCTAssertTrue(store.isReady(readyKey))
        XCTAssertTrue(store.isActive(workID: workID))

        store.cleanupUnfinished(keys: [readyKey, pendingKey], workID: workID)
        XCTAssertFalse(store.isActive(workID: workID))
        XCTAssertEqual(store.fraction(for: readyKey), 1)
    }

    // MARK: - 4. 后台传输路由策略与队列持久化 (Transport Policy & Queue Store)

    func testTransportPolicyRoutingForProxyAndPartialCache() throws {
        let direct = AppProxySettings(mode: .direct, host: "", port: 0, username: nil, password: nil)
        let openHTTP = AppProxySettings(mode: .http, host: "127.0.0.1", port: 7890, username: nil, password: nil)
        let authHTTP = AppProxySettings(mode: .http, host: "127.0.0.1", port: 7890, username: "u", password: "p")
        let socks5 = AppProxySettings(mode: .socks5, host: "127.0.0.1", port: 1080, username: nil, password: nil)

        XCTAssertEqual(
            BackgroundDownloadTransportPolicy.resolve(isPureOffline: false, proxy: direct, existingManifest: nil),
            .backgroundSession
        )
        XCTAssertEqual(
            BackgroundDownloadTransportPolicy.resolve(isPureOffline: false, proxy: openHTTP, existingManifest: nil),
            .backgroundSession
        )
        XCTAssertEqual(
            BackgroundDownloadTransportPolicy.resolve(isPureOffline: false, proxy: authHTTP, existingManifest: nil),
            .inProcessPrefetch(.authenticatedProxy)
        )
        XCTAssertEqual(
            BackgroundDownloadTransportPolicy.resolve(isPureOffline: false, proxy: socks5, existingManifest: nil),
            .inProcessPrefetch(.socks5Proxy)
        )
        XCTAssertEqual(
            BackgroundDownloadTransportPolicy.resolve(isPureOffline: true, proxy: direct, existingManifest: nil),
            .inProcessPrefetch(.pureOffline)
        )

        let key = try XCTUnwrap(AudioCacheKey(workId: 777, hash: "777/1"))
        let partialRange = try XCTUnwrap(ByteRange(lower: 0, upper: 1023))
        let partialManifest = AudioCacheManifest(
            key: key,
            contentLength: 4096,
            cachedRanges: RangeSet([partialRange]),
            createdAt: Date(),
            lastAccessedAt: Date(),
            isUserRetained: false
        )
        XCTAssertEqual(
            BackgroundDownloadTransportPolicy.resolve(isPureOffline: false, proxy: direct, existingManifest: partialManifest),
            .inProcessPrefetch(.partialRangeResume)
        )
    }

    func testBackgroundQueueStorePersistsAndReloadsJobs() throws {
        let root = try makeTempDir()
        let queueURL = root.appendingPathComponent("queue.json")
        let store = BackgroundAudioDownloadQueueStore(fileURL: queueURL)
        let key = try XCTUnwrap(AudioCacheKey(workId: 902_001, hash: "902001/1"))
        let url = try XCTUnwrap(URL(string: "https://api.asmr.one/api/media/stream/902001/1"))
        let job = BackgroundAudioDownloadJob(
            key: key,
            sourceURL: url,
            candidateURLs: [url],
            candidateIndex: 0,
            workID: 902_001,
            sourceID: "RJ00902001",
            title: "队列持久测试",
            circleName: "社团",
            coverURLString: "",
            tracks: [CachedTrackMetadata(hash: "902001/1", title: "Track 1", size: 2048)],
            pinRetained: true,
            expectedEpoch: 2,
            state: .queued,
            taskIdentifier: nil,
            bytesDownloaded: 0,
            totalBytes: 2048
        )
        store.save([job])

        let reloaded = BackgroundAudioDownloadQueueStore(fileURL: queueURL).load()
        XCTAssertEqual(reloaded, [job])
    }

    // MARK: - 5. 后台下载镜像轮换与提交闭环 (BackgroundDownloadManager E2E Mock)

    private final class MockDownloadURLProtocol: URLProtocol, @unchecked Sendable {
        struct MockResponse: Sendable {
            let statusCode: Int
            let headers: [String: String]
            let body: Data
        }

        private static let lock = NSLock()
        nonisolated(unsafe) private static var responders: [String: @Sendable (URLRequest) -> MockResponse] = [:]
        nonisolated(unsafe) private static var recordedHosts: [String: [String]] = [:]

        static func register(hostMarker: String, handler: @escaping @Sendable (URLRequest) -> MockResponse) {
            lock.withLock {
                responders[hostMarker] = handler
                recordedHosts[hostMarker] = []
            }
        }

        static func hosts(for hostMarker: String) -> [String] {
            lock.withLock { recordedHosts[hostMarker] ?? [] }
        }

        static func clear(hostMarker: String) {
            lock.withLock {
                responders.removeValue(forKey: hostMarker)
                recordedHosts.removeValue(forKey: hostMarker)
            }
        }

        override class func canInit(with request: URLRequest) -> Bool {
            guard let host = request.url?.host else { return false }
            return host.hasPrefix("api.asmr")
        }

        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let url = request.url, let host = url.host else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }
            let marker = url.path
            let handler: (@Sendable (URLRequest) -> MockResponse)? = Self.lock.withLock {
                Self.recordedHosts[marker, default: []].append(host)
                return Self.responders[marker]
            }
            guard let handler else {
                client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
                return
            }
            let mock = handler(request)
            let response = HTTPURLResponse(url: url, statusCode: mock.statusCode,
                                           httpVersion: "HTTP/1.1", headerFields: mock.headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !mock.body.isEmpty {
                client?.urlProtocol(self, didLoad: mock.body)
            }
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    func testBackgroundDownloadManagerRotatesMirrorAndCommitsZeroCopy() async throws {
        let root = try makeTempDir()
        let diskCache = AudioDiskCache.makeForTesting(rootURL: root.appendingPathComponent("audio", isDirectory: true),
                                                      availabilityProvider: { 1_000_000_000 })
        let settings = AudioCacheSettings(defaults: UserDefaults(suiteName: "NeiroBgTest-\(UUID().uuidString)")!)
        let maintenance = AudioCacheMaintenance(cache: diskCache, settings: settings, debounceInterval: 0.05)
        let metadataStore = CachedWorkMetadataStore(
            fileManager: .default,
            rootURL: root.appendingPathComponent("meta.json"),
            now: { Date() }
        )
        let queueStore = BackgroundAudioDownloadQueueStore(fileURL: root.appendingPathComponent("queue.json"))
        let progressStore = AudioCacheProgressStore.shared

        let workID = 903_001
        let hash = "\(workID)/77"
        let key = try XCTUnwrap(AudioCacheKey(workId: workID, hash: hash))
        defer { progressStore.remove(keys: [key]) }

        let markerPath = "/api/media/stream/\(workID)/77"
        let payload = Data(repeating: 0x6B, count: 2048)
        MockDownloadURLProtocol.register(hostMarker: markerPath) { request in
            if request.url?.host == "api.asmr-100.com" {
                return MockDownloadURLProtocol.MockResponse(statusCode: 502, headers: [:], body: Data())
            }
            return MockDownloadURLProtocol.MockResponse(
                statusCode: 200,
                headers: ["Content-Length": "\(payload.count)"],
                body: payload
            )
        }
        defer { MockDownloadURLProtocol.clear(hostMarker: markerPath) }

        let resolver = AudioStreamEndpointResolver(candidateProvider: {
            [EndpointID.mirror100.endpoint, EndpointID.official.endpoint]
        })
        let manager = BackgroundAudioDownloadManager(
            diskCache: diskCache,
            maintenance: maintenance,
            metadataStore: metadataStore,
            progressStore: progressStore,
            queueStore: queueStore,
            resolver: resolver,
            stagingDirectory: root.appendingPathComponent("staging", isDirectory: true),
            isPureOffline: { false },
            proxyProvider: { AppProxySettings(mode: .direct, host: "", port: 0, username: nil, password: nil) },
            sessionFactory: { baseConfig, delegate in
                let config = URLSessionConfiguration.ephemeral
                config.httpAdditionalHeaders = baseConfig.httpAdditionalHeaders
                config.protocolClasses = [MockDownloadURLProtocol.self]
                return URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
            }
        )

        let sourceURL = try XCTUnwrap(URL(string: "https://api.asmr.one\(markerPath)"))
        let request = try XCTUnwrap(AudioPrefetchRequest(
            key: key,
            sourceURL: sourceURL,
            workID: workID,
            sourceID: "RJ00903001",
            title: "后台镜像切换测试",
            circleName: "测试社团",
            coverURLString: "",
            tracks: [CachedTrackMetadata(hash: hash, title: "01.mp3", size: Int64(payload.count))],
            pinRetained: true
        ))

        let outcome = await manager.enqueueAndAwait(requests: [request], workID: workID)
        XCTAssertEqual(outcome, .completed)
        XCTAssertEqual(MockDownloadURLProtocol.hosts(for: markerPath), ["api.asmr-100.com", "api.asmr.one"])

        let manifest = try XCTUnwrap(try diskCache.manifest(for: key))
        XCTAssertTrue(manifest.isFullyCached)
        XCTAssertTrue(manifest.isUserRetained)
        let readRange = try XCTUnwrap(ByteRange(lower: 0, upper: Int64(payload.count) - 1))
        XCTAssertEqual(try diskCache.cachedData(for: key, range: readRange), payload)
        XCTAssertTrue(queueStore.load().isEmpty)
    }
}
