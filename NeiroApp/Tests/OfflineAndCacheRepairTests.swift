import Foundation
import XCTest
@testable import Neiro

/// 纯离线网络门禁、预取候选/元数据保护、以及缓存完整性校验与分块修复测试。
@MainActor
final class OfflineAndCacheRepairTests: XCTestCase {

    private var tempRoots: [URL] = []

    override func tearDown() {
        let fm = FileManager.default
        for root in tempRoots { try? fm.removeItem(at: root) }
        tempRoots.removeAll()
        super.tearDown()
    }

    private func makeTempDir() throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("NeiroOfflineRepairTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempRoots.append(dir)
        return dir
    }

    private func makeMaintenanceStack() throws -> (AudioCacheMaintenance, AudioDiskCache, CachedWorkMetadataStore) {
        let root = try makeTempDir()
        let cache = AudioDiskCache.makeForTesting(rootURL: root.appendingPathComponent("audio", isDirectory: true),
                                                  now: { Date() },
                                                  availabilityProvider: { 1_000_000_000 })
        let suite = UserDefaults(suiteName: "NeiroOfflineRepair-\(UUID().uuidString)")!
        let settings = AudioCacheSettings(defaults: suite)
        let maintenance = AudioCacheMaintenance(cache: cache, settings: settings, debounceInterval: 0.05)
        let metadataStore = CachedWorkMetadataStore(
            fileManager: .default,
            rootURL: root.appendingPathComponent("metadata.json"),
            now: { Date() }
        )
        return (maintenance, cache, metadataStore)
    }

    // MARK: - 测试替身

    private final class SpyEndpointRouter: EndpointRouting, @unchecked Sendable {
        private let lock = NSLock()
        private var _probeCount = 0

        var probeCount: Int { lock.withLock { _probeCount } }

        func probeAll() async throws -> [EndpointHealthSnapshot] {
            lock.withLock { _probeCount += 1 }
            return []
        }

        func select(snapshots: [EndpointHealthSnapshot],
                    at referenceDate: Date,
                    current: EndpointSelection?) -> EndpointSelection? {
            nil
        }
    }

    private final class ScopedMockURLProtocol: URLProtocol, @unchecked Sendable {
        struct ResponsePayload: Sendable {
            let statusCode: Int
            let headers: [String: String]
            let body: Data
        }

        private static let lock = NSLock()
        nonisolated(unsafe) private static var handlers: [String: @Sendable (URLRequest) -> ResponsePayload] = [:]
        nonisolated(unsafe) private static var recordedRequests: [String: [URLRequest]] = [:]

        static func register(token: String, handler: @escaping @Sendable (URLRequest) -> ResponsePayload) {
            lock.withLock {
                handlers[token] = handler
                recordedRequests[token] = []
            }
        }

        static func requests(for token: String) -> [URLRequest] {
            lock.withLock { recordedRequests[token] ?? [] }
        }

        static func clear(token: String) {
            lock.withLock {
                handlers.removeValue(forKey: token)
                recordedRequests.removeValue(forKey: token)
            }
        }

        override class func canInit(with request: URLRequest) -> Bool {
            request.value(forHTTPHeaderField: "X-Offline-Test-Token") != nil
        }

        override class func canonicalRequest(for request: URLRequest) -> URLRequest {
            request
        }

        override func startLoading() {
            guard let token = request.value(forHTTPHeaderField: "X-Offline-Test-Token"),
                  let url = request.url else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }
            let handler: (@Sendable (URLRequest) -> ResponsePayload)? = Self.lock.withLock {
                Self.recordedRequests[token, default: []].append(request)
                return Self.handlers[token]
            }
            guard let handler else {
                client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
                return
            }
            let payload = handler(request)
            guard let response = HTTPURLResponse(url: url,
                                                 statusCode: payload.statusCode,
                                                 httpVersion: "HTTP/1.1",
                                                 headerFields: payload.headers) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !payload.body.isEmpty {
                client?.urlProtocol(self, didLoad: payload.body)
            }
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private func makeMockSession(token: String) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpAdditionalHeaders = ["X-Offline-Test-Token": token]
        config.protocolClasses = [ScopedMockURLProtocol.self]
        return URLSession(configuration: config)
    }

    nonisolated private static func parseRangeHeader(_ header: String?) -> (Int64, Int64)? {
        guard let header, header.lowercased().hasPrefix("bytes=") else { return nil }
        let spec = header.dropFirst("bytes=".count)
        let parts = spec.split(separator: "-", maxSplits: 1)
        guard parts.count == 2,
              let lower = Int64(parts[0]),
              let upper = Int64(parts[1]),
              lower <= upper else { return nil }
        return (lower, upper)
    }

    // MARK: - 1. 纯离线模式中心门禁

    func testPureOfflineProtocolBlocksRemoteAndAllowsLoopback() throws {
        let remote = URLRequest(url: try XCTUnwrap(URL(string: "https://api.asmr.one/api/works")))
        let loopbackIPv4 = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:8080/local.m3u8")))
        let loopbackHost = URLRequest(url: try XCTUnwrap(URL(string: "http://localhost:8080/seg.ts")))
        let loopbackIPv6 = URLRequest(url: try XCTUnwrap(URL(string: "http://[::1]:8080/seg.ts")))
        let localFile = URLRequest(url: try XCTUnwrap(URL(string: "file:///tmp/audio.mp3")))

        XCTAssertTrue(PureOfflineBlockingURLProtocol.shouldBlock(remote, isPureOffline: true))
        XCTAssertFalse(PureOfflineBlockingURLProtocol.shouldBlock(remote, isPureOffline: false))
        XCTAssertFalse(PureOfflineBlockingURLProtocol.shouldBlock(loopbackIPv4, isPureOffline: true))
        XCTAssertFalse(PureOfflineBlockingURLProtocol.shouldBlock(loopbackHost, isPureOffline: true))
        XCTAssertFalse(PureOfflineBlockingURLProtocol.shouldBlock(loopbackIPv6, isPureOffline: true))
        XCTAssertFalse(PureOfflineBlockingURLProtocol.shouldBlock(localFile, isPureOffline: true))
    }

    func testAppNetworkSessionsBlocksRemoteAndAllowsLoopbackWhenPureOffline() async throws {
        let previousOffline = APIClient.isPureOfflineMode
        defer { APIClient.isPureOfflineMode = previousOffline }

        let token = UUID().uuidString
        ScopedMockURLProtocol.register(token: token) { _ in
            ScopedMockURLProtocol.ResponsePayload(statusCode: 200, headers: [:], body: Data("ok".utf8))
        }
        defer { ScopedMockURLProtocol.clear(token: token) }

        let pool = AppNetworkSessions(
            settings: { AppProxySettings(mode: .direct, host: "", port: 0, username: nil, password: nil) }
        )
        let config = URLSessionConfiguration.ephemeral
        config.httpAdditionalHeaders = ["X-Offline-Test-Token": token]
        config.protocolClasses = [ScopedMockURLProtocol.self]
        let managed = pool.make(configuration: config)
        defer { pool.invalidate(managed) }

        APIClient.isPureOfflineMode = true
        let remoteReq = URLRequest(url: try XCTUnwrap(URL(string: "https://offline-gate.test/api/works")))
        do {
            _ = try await pool.current(managed).data(for: remoteReq)
            XCTFail("纯离线模式应拦截外网请求")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .notConnectedToInternet)
        }
        XCTAssertTrue(ScopedMockURLProtocol.requests(for: token).isEmpty)

        let loopbackReq = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:8080/local.m3u8")))
        let (localData, _) = try await pool.current(managed).data(for: loopbackReq)
        XCTAssertEqual(localData, Data("ok".utf8))
        XCTAssertEqual(ScopedMockURLProtocol.requests(for: token).count, 1)

        APIClient.isPureOfflineMode = false
        let onlineSession = try pool.current(managed)
        XCTAssertEqual(onlineSession.configuration.protocolClasses?.first.map { ObjectIdentifier($0) },
                       ObjectIdentifier(ScopedMockURLProtocol.self))
        let (remoteData, _) = try await onlineSession.data(for: remoteReq)
        XCTAssertEqual(remoteData, Data("ok".utf8))
    }

    func testEndpointSettingsStoreShortCircuitsInPureOfflineMode() async {
        let spy = SpyEndpointRouter()
        let suite = UserDefaults(suiteName: "NeiroEndpointOffline-\(UUID().uuidString)")!
        let store = EndpointSettingsStore(router: spy,
                                          defaults: suite,
                                          clock: { Date() },
                                          policy: nil,
                                          isPureOfflineMode: { true })

        store.startRoutingMeasurementIfNeeded()
        store.startMeasurement()
        await store.refreshForRoutingIfNeeded()
        await store.measure()

        XCTAssertEqual(spy.probeCount, 0)
        XCTAssertFalse(store.hasInFlightMeasurement)
        XCTAssertEqual(store.state, .idle)
    }

    // MARK: - 2. 预取代理接入、白名单/优先级与批量元数据保护

    func testPrefetchMakeHTTPClientUsesManagedAppNetworkSession() {
        let client = AudioPrefetchCoordinator.makeHTTPClient()
        defer { AppNetworkSessions.shared.invalidate(client.session) }
        XCTAssertTrue(AppNetworkSessions.shared.isManaged(client.session))
    }

    func testPrefetchFetchCandidatesRejectsExternalAndPreservesPriorityOrder() async throws {
        let (maintenance, cache, metadataStore) = try makeMaintenanceStack()
        let resolver = AudioStreamEndpointResolver(candidateProvider: {
            [
                EndpointID.mirror300.endpoint,
                EndpointID.official.endpoint,
                EndpointID.mirror100.endpoint,
                EndpointID.official.endpoint
            ]
        })
        let coordinator = AudioPrefetchCoordinator(
            diskCache: cache,
            maintenance: maintenance,
            metadataStore: metadataStore,
            httpClient: AudioCacheHTTPClient(session: URLSession(configuration: .ephemeral)),
            resolver: resolver
        )

        let externalURL = try XCTUnwrap(URL(string: "https://external.example.com/audio/track.mp3"))
        let externalCandidates = await coordinator.fetchCandidates(for: externalURL)
        XCTAssertTrue(externalCandidates.isEmpty, "外源 URL 不得被重写为 asmr.one 镜像")

        let officialURL = try XCTUnwrap(URL(string: "https://api.asmr.one/api/media/stream/100/1"))
        let orderedCandidates = await coordinator.fetchCandidates(for: officialURL)
        XCTAssertEqual(orderedCandidates.compactMap(\.host), [
            "api.asmr-300.com",
            "api.asmr.one",
            "api.asmr-100.com"
        ])
    }

    func testPrefetchBatchDoesNotMarkUntouchedTracksComplete() async throws {
        let previousOffline = APIClient.isPureOfflineMode
        APIClient.isPureOfflineMode = false
        defer { APIClient.isPureOfflineMode = previousOffline }

        let (maintenance, cache, metadataStore) = try makeMaintenanceStack()
        // 预先落库第 3 轨已完成，验证批量更新时既有已完成轨不会被降级。
        metadataStore.recordTracks(
            workID: 100,
            sourceID: "RJ00000100",
            title: "测试作品",
            circleName: "社团",
            coverURLString: "",
            tracks: [CachedTrackMetadata(hash: "100/3", title: "已缓存轨", size: 256, progress: nil)]
        )

        let token = UUID().uuidString
        let payload = Data(repeating: 0x41, count: 512)
        ScopedMockURLProtocol.register(token: token) { req in
            let total = Int64(payload.count)
            let (lower, upper) = Self.parseRangeHeader(req.value(forHTTPHeaderField: "Range")) ?? (0, total - 1)
            let clampedUpper = Swift.min(upper, total - 1)
            let slice = payload.subdata(in: Int(lower)..<Int(clampedUpper + 1))
            return ScopedMockURLProtocol.ResponsePayload(
                statusCode: 206,
                headers: [
                    "Content-Range": "bytes \(lower)-\(clampedUpper)/\(total)",
                    "Content-Length": "\(slice.count)"
                ],
                body: slice
            )
        }
        defer { ScopedMockURLProtocol.clear(token: token) }

        let session = makeMockSession(token: token)
        defer { session.invalidateAndCancel() }

        let coordinator = AudioPrefetchCoordinator(
            diskCache: cache,
            maintenance: maintenance,
            metadataStore: metadataStore,
            httpClient: AudioCacheHTTPClient(session: session),
            resolver: AudioStreamEndpointResolver(candidateProvider: { [EndpointID.official.endpoint] })
        )

        let tracks = [
            CachedTrackMetadata(hash: "100/1", title: "第一轨", size: 512),
            CachedTrackMetadata(hash: "100/2", title: "未开始轨", size: 512),
            CachedTrackMetadata(hash: "100/3", title: "已缓存轨", size: 256)
        ]
        let req1 = try XCTUnwrap(AudioPrefetchRequest(
            key: try XCTUnwrap(AudioCacheKey(workId: 100, hash: "100/1")),
            sourceURL: try XCTUnwrap(URL(string: "https://api.asmr.one/api/media/stream/100/1")),
            workID: 100,
            sourceID: "RJ00000100",
            title: "测试作品",
            circleName: "社团",
            coverURLString: "",
            tracks: tracks,
            pinRetained: false
        ))

        let outcome = await coordinator.prefetch(req1, workID: 100)
        XCTAssertEqual(outcome, .completed)

        let stored = try XCTUnwrap(metadataStore.snapshot(for: 100)?.tracks)
        XCTAssertEqual(stored["100/1"]?.isComplete, true)
        XCTAssertEqual(stored["100/2"]?.isComplete, false, "未下载的同批音轨不得被标记为已完成")
        XCTAssertEqual(stored["100/2"]?.progress, 0)
        XCTAssertEqual(stored["100/3"]?.isComplete, true, "既有已完成音轨应保持完整状态")
    }

    // MARK: - 3. 缓存完整性校验与分块自动修复

    func testCheckCacheIntegrityDoesNotFalseFlagUnpinnedSeekPartialCache() async throws {
        let (maintenance, cache, _) = try makeMaintenanceStack()
        let key = try XCTUnwrap(AudioCacheKey(workId: 200, hash: "200/1"))
        let midRange = try XCTUnwrap(ByteRange(lower: 1024, upper: 2047))
        try cache.writeRange(key: key,
                             contentLength: 4096,
                             range: midRange,
                             data: Data(repeating: 0x5A, count: 1024))

        let report = try await maintenance.checkCacheIntegrity(forWorkIDs: [200])
        XCTAssertEqual(report.totalChecked, 1)
        XCTAssertEqual(report.healthyCount, 1)
        XCTAssertTrue(report.corruptedKeys.isEmpty)
    }

    func testHealMissingFragmentsResetsCorruptFullEntryAndHealsInChunks() async throws {
        let previousOffline = APIClient.isPureOfflineMode
        APIClient.isPureOfflineMode = false
        defer { APIClient.isPureOfflineMode = previousOffline }

        let (maintenance, cache, _) = try makeMaintenanceStack()
        let key = try XCTUnwrap(AudioCacheKey(workId: 201, hash: "201/fileA"))
        let fullRange = try XCTUnwrap(ByteRange(lower: 0, upper: 1023))
        // 写入全零损坏文件并置保留标记：清单已声明全覆盖，旧逻辑会因为 missingRanges 为空跳过修复。
        try cache.writeRange(key: key,
                             contentLength: 1024,
                             range: fullRange,
                             data: Data(count: 1024))
        try cache.setUserRetained(key, retained: true)

        let before = try await maintenance.checkCacheIntegrity(forWorkIDs: [201])
        XCTAssertEqual(before.corruptedKeys, [key])

        let validPayload = Data((0..<1024).map { UInt8(($0 % 251) + 1) })
        let token = UUID().uuidString
        ScopedMockURLProtocol.register(token: token) { req in
            let total = Int64(validPayload.count)
            let (lower, upper) = Self.parseRangeHeader(req.value(forHTTPHeaderField: "Range")) ?? (0, total - 1)
            let clampedUpper = Swift.min(upper, total - 1)
            let slice = validPayload.subdata(in: Int(lower)..<Int(clampedUpper + 1))
            return ScopedMockURLProtocol.ResponsePayload(
                statusCode: 206,
                headers: [
                    "Content-Range": "bytes \(lower)-\(clampedUpper)/\(total)",
                    "Content-Length": "\(slice.count)"
                ],
                body: slice
            )
        }
        defer { ScopedMockURLProtocol.clear(token: token) }

        let session = makeMockSession(token: token)
        defer { session.invalidateAndCancel() }
        let api = AsmrAPI(client: APIClient())

        let healed = await maintenance.healMissingFragments(for: [key], api: api, session: session, chunkBytes: 300)
        XCTAssertEqual(healed, 1)
        XCTAssertEqual(maintenance.protectionCount(for: key), 0)

        let requests = ScopedMockURLProtocol.requests(for: token)
        XCTAssertEqual(requests.count, 4, "1024 字节按 300 字节分块应拆为 4 次 Range 请求")
        XCTAssertEqual(requests.map { $0.value(forHTTPHeaderField: "Range") }, [
            "bytes=0-299",
            "bytes=300-599",
            "bytes=600-899",
            "bytes=900-1023"
        ])

        let after = try await maintenance.checkCacheIntegrity(forWorkIDs: [201])
        XCTAssertTrue(after.isHealthy)
        XCTAssertEqual(try cache.cachedData(for: key, range: fullRange), validPayload)
        XCTAssertEqual(try cache.manifest(for: key)?.isUserRetained, true)
    }

    func testHealMissingFragmentsSkipsNetworkInPureOfflineMode() async throws {
        let previousOffline = APIClient.isPureOfflineMode
        APIClient.isPureOfflineMode = true
        defer { APIClient.isPureOfflineMode = previousOffline }

        let (maintenance, cache, _) = try makeMaintenanceStack()
        let key = try XCTUnwrap(AudioCacheKey(workId: 202, hash: "202/fileB"))
        try cache.writeRange(key: key,
                             contentLength: 512,
                             range: try XCTUnwrap(ByteRange(lower: 0, upper: 511)),
                             data: Data(count: 512))

        let token = UUID().uuidString
        ScopedMockURLProtocol.register(token: token) { _ in
            ScopedMockURLProtocol.ResponsePayload(statusCode: 200, headers: [:], body: Data(repeating: 1, count: 512))
        }
        defer { ScopedMockURLProtocol.clear(token: token) }

        let session = makeMockSession(token: token)
        defer { session.invalidateAndCancel() }
        let api = AsmrAPI(client: APIClient())

        let healed = await maintenance.healMissingFragments(for: [key], api: api, session: session, chunkBytes: 256)
        XCTAssertEqual(healed, 0)
        XCTAssertTrue(ScopedMockURLProtocol.requests(for: token).isEmpty)
    }

    func testHealMissingFragmentsRejectsUnexpected200ForPartialGap() async throws {
        let previousOffline = APIClient.isPureOfflineMode
        APIClient.isPureOfflineMode = false
        defer { APIClient.isPureOfflineMode = previousOffline }

        let (maintenance, cache, _) = try makeMaintenanceStack()
        let key = try XCTUnwrap(AudioCacheKey(workId: 203, hash: "203/fileC"))
        let head = try XCTUnwrap(ByteRange(lower: 0, upper: 299))
        try cache.writeRange(key: key,
                             contentLength: 600,
                             range: head,
                             data: Data(repeating: 0x33, count: 300))

        let token = UUID().uuidString
        ScopedMockURLProtocol.register(token: token) { _ in
            // 仅请求后半段缺口时服务端返回 200，不得直接写入偏移 300。
            ScopedMockURLProtocol.ResponsePayload(statusCode: 200,
                                                  headers: ["Content-Length": "300"],
                                                  body: Data(repeating: 0x77, count: 300))
        }
        defer { ScopedMockURLProtocol.clear(token: token) }

        let session = makeMockSession(token: token)
        defer { session.invalidateAndCancel() }
        let api = AsmrAPI(client: APIClient())

        let healed = await maintenance.healMissingFragments(for: [key], api: api, session: session, chunkBytes: 300)
        XCTAssertEqual(healed, 0)
        let tail = try XCTUnwrap(ByteRange(lower: 300, upper: 599))
        XCTAssertNil(try cache.cachedData(for: key, range: tail))
    }
}
