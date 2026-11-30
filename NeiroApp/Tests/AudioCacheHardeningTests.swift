import Foundation
import XCTest
@testable import Neiro

final class AudioCacheHardeningTests: XCTestCase {
    private let chunk = AudioCacheResourceLoader.maxResponseChunkBytes

    func testBackSeekCompletesWhenDiskRejectsWritesAndMemoryIsFull() async throws {
        let fixture = CacheHTTPFixture.rangeServer(contentLength: 32 * chunk)
        let session = makeSession()
        defer { session.invalidateAndCancel(); CacheStreamingURLProtocol.remove(fixture) }
        let loader = makeLoader(fixture: fixture, session: session)
        defer { loader.cancel() }
        for index in 8..<16 {
            _ = try await loader.load(range: range(index), contentLength: 32 * chunk, preferredURL: fixture.url)
        }
        let data = try await loadWithTimeout(loader, range: range(0), url: fixture.url)
        XCTAssertEqual(data, Data(repeating: 0, count: Int(chunk)))
        XCTAssertEqual(fixture.requestCount, 9, "回拖只补一次缺口，不能因拒写重复回源")
    }

    func testRequestRetainsBytesEvictedByConcurrentLoadsWhileWriteIsSuspended() async throws {
        let fixture = CacheHTTPFixture.rangeServer(contentLength: 32 * chunk)
        let session = makeSession()
        defer { session.invalidateAndCancel(); CacheStreamingURLProtocol.remove(fixture) }
        let entered = expectation(description: "low range reached cache write")
        let gate = CacheWriteGate()
        defer { Task { await gate.release() } }
        let store = SuspendingRejectingCacheStore(gate: gate, entered: entered)
        let loader = makeLoader(fixture: fixture, session: session, store: store)
        defer { loader.cancel() }
        let lowRange = range(0)
        let total = 32 * chunk
        let pending = Task { try await self.loadWithTimeout(loader, range: lowRange, url: fixture.url) }
        defer { pending.cancel() }
        await fulfillment(of: [entered], timeout: 2)
        for index in 8..<16 {
            _ = try await loader.load(range: range(index), contentLength: total, preferredURL: fixture.url)
        }
        await gate.release()
        let data = try await pending.value
        XCTAssertEqual(data, Data(repeating: 0, count: Int(chunk)))
        XCTAssertEqual(fixture.requestCount, 9, "当前请求不依赖被其他请求淘汰的共享窗口")
    }

    func testBackSeekUsesDiskDataWhenMemoryWindowIsFull() async throws {
        let fixture = CacheHTTPFixture.rangeServer(contentLength: 32 * chunk)
        let session = makeSession()
        defer { session.invalidateAndCancel(); CacheStreamingURLProtocol.remove(fixture) }
        let store = ReadOnlyLowRangeCacheStore(range: range(0), contentLength: 32 * chunk)
        let loader = makeLoader(fixture: fixture, session: session, store: store)
        defer { loader.cancel() }
        for index in 8..<16 {
            _ = try await loader.load(range: range(index), contentLength: 32 * chunk, preferredURL: fixture.url)
        }
        let data = try await loadWithTimeout(loader, range: range(0), url: fixture.url)
        XCTAssertEqual(data, Data(repeating: 0xA5, count: Int(chunk)))
        XCTAssertEqual(fixture.requestCount, 8, "磁盘读出的片段必须由当前请求持有")
    }

    func testIgnoredRange200FinishesAtHeadersWithoutWaitingForBody() async throws {
        let fixture = CacheHTTPFixture(response: .init(
            status: 200, headers: ["Content-Length": "1000000000"], chunks: [], holdsOpen: true))
        let response = try await fetch(fixture)
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertTrue(response.data.isEmpty)
    }

    func testOversized206ProbeAndFetchAreRejectedAtHeaders() async throws {
        for headers in [
            ["Content-Range": "bytes 0-99999999/100000000"],
            ["Content-Range": "bytes 0-0/100000000", "Content-Length": "100000000"]
        ] {
            let fixture = CacheHTTPFixture(response: .init(status: 206, headers: headers, chunks: [], holdsOpen: true))
            do {
                _ = try await fetch(fixture)
                XCTFail("超大 206 必须在 body 开始前拒绝")
            } catch {
                XCTAssertEqual(error as? AudioCacheResourceLoaderError, .nativeFallback, "实际错误：\(error)")
            }
        }
    }

    func testMissingAndLyingContentLengthCannotExceedContentRangeDuringReceive() async throws {
        for extraHeaders in [[:], ["Content-Length": "1"]] {
            let headers = ["Content-Range": "bytes 0-15/100"].merging(extraHeaders) { _, new in new }
            let fixture = CacheHTTPFixture(response: .init(
                status: 206, headers: headers,
                chunks: [Data(repeating: 1, count: 8), Data(repeating: 2, count: 8), Data(repeating: 3, count: 8)],
                holdsOpen: true))
            do {
                _ = try await fetch(fixture)
                XCTFail("实际接收超限时须取消，不能等待整个 body")
            } catch {
                XCTAssertEqual(error as? AudioCacheResourceLoaderError, .dataLengthMismatch, "实际错误：\(error)")
            }
        }
    }

    func testConcurrentTransfersKeepIndependentBuffers() async throws {
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let fixtures = (1...4).map { value in
            CacheHTTPFixture(response: .init(status: 206, headers: ["Content-Range": "bytes 0-15/100"],
                chunks: [Data(repeating: UInt8(value), count: 8), Data(repeating: UInt8(value), count: 8)]))
        }
        defer { fixtures.forEach(CacheStreamingURLProtocol.remove) }
        let client = AudioCacheHTTPClient(session: session)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for (index, fixture) in fixtures.enumerated() {
                group.addTask {
                    let response = try await client.fetch(url: fixture.url, range: ByteRange(lower: 0, upper: 15)!)
                    XCTAssertEqual(response.data, Data(repeating: UInt8(index + 1), count: 16))
                }
            }
            try await group.waitForAll()
        }
    }

    func testCancellationStopsAnOpenStreamingTransfer() async throws {
        let started = expectation(description: "response started")
        let stopped = expectation(description: "network task cancelled")
        let fixture = CacheHTTPFixture(response: .init(
            status: 206, headers: ["Content-Range": "bytes 0-15/100"], chunks: [], holdsOpen: true),
            onStart: { started.fulfill() }, onStop: { stopped.fulfill() })
        let session = makeSession()
        defer { session.invalidateAndCancel(); CacheStreamingURLProtocol.remove(fixture) }
        let client = AudioCacheHTTPClient(session: session)
        let task = Task { try await client.fetch(url: fixture.url, range: ByteRange(lower: 0, upper: 15)!) }
        await fulfillment(of: [started], timeout: 2)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("取消必须返回取消错误")
        } catch {
            XCTAssertTrue(AudioResourceHTTPPolicy.isCancellation(error))
        }
        await fulfillment(of: [stopped], timeout: 2)
    }

    private func range(_ index: Int) -> ByteRange {
        ByteRange(lower: Int64(index) * chunk, upper: Int64(index + 1) * chunk - 1)!
    }

    private func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CacheStreamingURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    private func makeLoader(fixture: CacheHTTPFixture, session: URLSession,
                            store: any AudioRangeCacheStore = NoopAudioRangeCacheStore()) -> AudioCacheResourceLoader {
        AudioCacheResourceLoader(sourceURL: fixture.url, cacheKey: AudioCacheKey(workId: 1, hash: "cache-test")!,
            generation: 1, generationGate: AudioResourceGenerationGate(initialValue: 1), cacheStore: store,
            resolver: AudioStreamEndpointResolver(candidateProvider: { [] }), httpClient: AudioCacheHTTPClient(session: session))
    }

    private func loadWithTimeout(_ loader: AudioCacheResourceLoader, range: ByteRange, url: URL) async throws -> Data {
        let total = 32 * chunk
        return try await withThrowingTaskGroup(of: Data.self) { group in
            group.addTask { try await loader.load(range: range, contentLength: total, preferredURL: url) }
            group.addTask {
                try await Task.sleep(nanoseconds: 2_000_000_000)
                throw URLError(.timedOut)
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    private func fetch(_ fixture: CacheHTTPFixture) async throws -> AudioHTTPResponse {
        let session = makeSession()
        defer { session.invalidateAndCancel(); CacheStreamingURLProtocol.remove(fixture) }
        let client = AudioCacheHTTPClient(session: session)
        return try await withThrowingTaskGroup(of: AudioHTTPResponse.self) { group in
            group.addTask { try await client.fetch(url: fixture.url, range: ByteRange(lower: 0, upper: 0)!) }
            group.addTask {
                try await Task.sleep(nanoseconds: 2_000_000_000)
                throw URLError(.timedOut)
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }
}

private actor CacheWriteGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    func wait() async {
        if released { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

private struct SuspendingRejectingCacheStore: AudioRangeCacheStore {
    let gate: CacheWriteGate
    let entered: XCTestExpectation
    func currentWriteEpoch() async -> UInt64 { 1 }
    func manifest(for key: AudioCacheKey) async throws -> AudioCacheManifest? { nil }
    func read(key: AudioCacheKey, range: ByteRange) async throws -> Data? { nil }
    func write(key: AudioCacheKey, range: ByteRange, data: Data, contentLength: Int64, expectedEpoch: UInt64) async throws -> Bool {
        if range.lower == 0 { entered.fulfill(); await gate.wait() }
        return false
    }
}

private struct ReadOnlyLowRangeCacheStore: AudioRangeCacheStore {
    let range: ByteRange
    let contentLength: Int64
    func currentWriteEpoch() async -> UInt64 { 1 }
    func manifest(for key: AudioCacheKey) async throws -> AudioCacheManifest? {
        AudioCacheManifest(key: key, contentLength: contentLength, cachedRanges: RangeSet([range]),
            createdAt: Date(), lastAccessedAt: Date(), isUserRetained: false)
    }
    func read(key: AudioCacheKey, range: ByteRange) async throws -> Data? {
        guard RangeSet([self.range]).covers(range) else { return nil }
        return Data(repeating: 0xA5, count: Int(range.length))
    }
    func write(key: AudioCacheKey, range: ByteRange, data: Data, contentLength: Int64, expectedEpoch: UInt64) async throws -> Bool { false }
}

private final class CacheHTTPFixture: @unchecked Sendable {
    struct Response: Sendable {
        let status: Int
        let headers: [String: String]
        let chunks: [Data]
        var holdsOpen = false
    }
    let url = URL(string: "https://cache.test/\(UUID().uuidString)")!
    let onStart: @Sendable () -> Void
    let onStop: @Sendable () -> Void
    private let responder: @Sendable (URLRequest) throws -> Response
    private let lock = NSLock()
    private var requests = 0
    var requestCount: Int { lock.lock(); defer { lock.unlock() }; return requests }

    init(response: Response, onStart: @escaping @Sendable () -> Void = {}, onStop: @escaping @Sendable () -> Void = {}) {
        self.responder = { _ in response }
        self.onStart = onStart
        self.onStop = onStop
        CacheStreamingURLProtocol.register(self)
    }

    private init(responder: @escaping @Sendable (URLRequest) throws -> Response) {
        self.responder = responder
        self.onStart = {}
        self.onStop = {}
        CacheStreamingURLProtocol.register(self)
    }

    func respond(to request: URLRequest) throws -> Response {
        lock.lock(); requests += 1; lock.unlock()
        return try responder(request)
    }

    static func rangeServer(contentLength: Int64) -> CacheHTTPFixture {
        CacheHTTPFixture { request in
            let bounds = (request.value(forHTTPHeaderField: "Range") ?? "").dropFirst(6).split(separator: "-")
            guard bounds.count == 2, let lower = Int64(bounds[0]), let upper = Int64(bounds[1]), upper >= lower else {
                throw URLError(.badServerResponse)
            }
            return Response(status: 206, headers: ["Content-Range": "bytes \(lower)-\(upper)/\(contentLength)"],
                chunks: [Data(repeating: UInt8((lower / (1024 * 1024)) % 256), count: Int(upper - lower + 1))])
        }
    }
}

/// 分批送达且可以故意不结束 body；只有取消底层 task 才会 stopLoading。
private final class CacheStreamingURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private static var fixtures: [URL: CacheHTTPFixture] = [:]
    private let stateLock = NSLock()
    private var stopped = false
    private var fixture: CacheHTTPFixture?

    static func register(_ fixture: CacheHTTPFixture) {
        lock.lock(); defer { lock.unlock() }; fixtures[fixture.url] = fixture
    }
    static func remove(_ fixture: CacheHTTPFixture) {
        lock.lock(); defer { lock.unlock() }; fixtures.removeValue(forKey: fixture.url)
    }
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "cache.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let fixture = request.url.flatMap { Self.fixtures[$0] }
        Self.lock.unlock()
        guard let fixture else { client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable)); return }
        stateLock.lock(); self.fixture = fixture; stateLock.unlock()
        do {
            let response = try fixture.respond(to: request)
            // 明确 MIME，避免 URLSession 等待 body 嗅探而延迟交付未结束响应的头部。
            let headers = ["Content-Type": "audio/mpeg"].merging(response.headers) { _, supplied in supplied }
            let http = HTTPURLResponse(url: fixture.url, statusCode: response.status, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
            fixture.onStart()
            send(response, index: 0)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    private func send(_ response: CacheHTTPFixture.Response, index: Int) {
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.005) { [weak self] in
            guard let self else { return }
            self.stateLock.lock(); let stopped = self.stopped; self.stateLock.unlock()
            guard !stopped else { return }
            if index < response.chunks.count {
                self.client?.urlProtocol(self, didLoad: response.chunks[index])
                self.send(response, index: index + 1)
            } else if !response.holdsOpen {
                self.client?.urlProtocolDidFinishLoading(self)
            }
        }
    }

    override func stopLoading() {
        stateLock.lock()
        let firstStop = !stopped
        stopped = true
        let fixture = self.fixture
        stateLock.unlock()
        if firstStop { fixture?.onStop() }
    }
}
