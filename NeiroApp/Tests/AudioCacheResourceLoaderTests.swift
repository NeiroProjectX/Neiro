import Foundation
import XCTest
@testable import Neiro

// MARK: - ResourceLoader 行为测试
/// 使用 URLProtocol mock 验证 HTTP 策略、缓存、并发去重与路由，不访问真实服务。
final class AudioCacheResourceLoaderTests: XCTestCase {
    private let sourceURL = URL(string: "https://api.asmr.one/api/media/stream/1614939/1895968")!
    private let preferredURL = URL(string: "https://api.asmr.one/")!

    // MARK: - URL 与端点解析

    func testAssetURLUsesCustomSchemeAndCarriesStableIdentity() throws {
        let key = try XCTUnwrap(AudioCacheKey(workId: 123, hash: "1614939/1895968"))
        let assetURL = try XCTUnwrap(
            AudioCacheResourceLoader.assetURL(for: sourceURL, key: key, generation: 7))
        let components = try XCTUnwrap(URLComponents(url: assetURL, resolvingAgainstBaseURL: false))
        let query = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).compactMap { item in
            item.value.map { (item.name, $0) }
        })

        XCTAssertEqual(components.scheme, AudioCacheResourceLoader.scheme)
        XCTAssertEqual(components.host, "resource")
        XCTAssertEqual(query["url"], sourceURL.absoluteString)
        XCTAssertEqual(query["generation"], "7")
        XCTAssertEqual(query["workId"], "123")
        XCTAssertEqual(query["hash"], "1614939/1895968")
    }

    func testAssetURLRejectsNonHTTPSource() {
        let fileURL = URL(fileURLWithPath: "/tmp/audio.mp3")
        XCTAssertNil(AudioCacheResourceLoader.assetURL(for: fileURL, key: nil, generation: 1))
    }

    func testEndpointResolverKeepsSourceThenOfficialMirrorOrder() {
        // 默认候选使用 provider 顺序，所有端点都保留资源路径。
        let candidates = AudioStreamEndpointResolver.default.candidates(for: sourceURL)
        XCTAssertEqual(candidates.map(\.host), [
            "api.asmr.one",
            "api.asmr-100.com",
            "api.asmr-200.com",
            "api.asmr-300.com"
        ])
        XCTAssertTrue(candidates.allSatisfy { $0.path == sourceURL.path })
    }

    /// 即使源地址来自镜像，也遵循 provider 排序而不优先源站。
    func testEndpointResolverFollowsProviderOrderOverSourceHost() {
        let mirrorURL = URL(string: "https://api.asmr-100.com/api/media/stream/1614939/1895968")!
        let candidates = AudioStreamEndpointResolver.default.candidates(for: mirrorURL)
        XCTAssertEqual(candidates.map(\.host), [
            "api.asmr.one",
            "api.asmr-100.com",
            "api.asmr-200.com",
            "api.asmr-300.com"
        ])
        XCTAssertEqual(Set(candidates.compactMap(\.host)).count, 4)
        XCTAssertTrue(candidates.allSatisfy { $0.path == mirrorURL.path }, "path/query 须重写到各 endpoint")
    }

    /// 验证注入的候选顺序不会被源地址顺序覆盖。
    func testEndpointResolverUsesInjectedCandidateProvider() {
        let pinned = AudioStreamEndpointResolver(
            candidateProvider: { [EndpointID.mirror200.endpoint, EndpointID.official.endpoint] })
        let candidates = pinned.candidates(for: sourceURL)
        XCTAssertEqual(candidates.map(\.host), ["api.asmr-200.com", "api.asmr.one"])
    }

    /// 验证单镜像候选源不会追加其他地址。
    func testEndpointResolverSingleMirrorProviderReturnsOnlyThatMirror() {
        let pinned = AudioStreamEndpointResolver(
            candidateProvider: { [EndpointID.mirror200.endpoint] })
        let candidates = pinned.candidates(for: sourceURL)
        XCTAssertEqual(candidates.map(\.host), ["api.asmr-200.com"], "manual pinned 仅 1 候选，不含 source")
        XCTAssertEqual(candidates.count, 1)
    }

    /// provider 为空时仅回退到原始源地址。
    func testEndpointResolverEmptyProviderFallsBackToSource() {
        let empty = AudioStreamEndpointResolver(candidateProvider: { [] })
        let candidates = empty.candidates(for: sourceURL)
        XCTAssertEqual(candidates, [sourceURL], "空 provider 回退 sourceURL")
    }

    // MARK: - Range 与 Content-Range

    func testContentRangeParsesInclusiveBoundsAndTotal() throws {
        let parsed = try XCTUnwrap(
            AudioResourceHTTPPolicy.parseContentRange("bytes 0-0/70108481"))
        XCTAssertEqual(parsed.range, ByteRange(lower: 0, upper: 0))
        XCTAssertEqual(parsed.contentLength, 70_108_481)

        let larger = try XCTUnwrap(
            AudioResourceHTTPPolicy.parseContentRange("BYTES 1024-2047/70108481"))
        XCTAssertEqual(larger.range, ByteRange(lower: 1024, upper: 2047))
        XCTAssertEqual(larger.range.length, 1024)
    }

    func testContentRangeRejectsMalformedOrOverflowValues() {
        XCTAssertNil(AudioResourceHTTPPolicy.parseContentRange("bytes */70108481"))
        XCTAssertNil(AudioResourceHTTPPolicy.parseContentRange("bytes 0-0/*"))
        XCTAssertNil(AudioResourceHTTPPolicy.parseContentRange("bytes 0-70108481/70108481"))
        XCTAssertNil(AudioResourceHTTPPolicy.parseContentRange("bytes -1-0/10"))
        XCTAssertNil(AudioResourceHTTPPolicy.parseContentRange("bytes 0-0/9223372036854775808"))
        XCTAssertNil(AudioResourceHTTPPolicy.parseContentRange("not-a-range"))
    }

    func testRequestedRangeClampsToKnownContentLengthAndRejectsOverflow() {
        XCTAssertEqual(
            AudioResourceHTTPPolicy.requestedRange(offset: 95, length: 10, contentLength: 100),
            ByteRange(lower: 95, upper: 99))
        XCTAssertEqual(
            AudioResourceHTTPPolicy.requestedRange(offset: 10, length: 5, contentLength: nil),
            ByteRange(lower: 10, upper: 14))
        XCTAssertNil(AudioResourceHTTPPolicy.requestedRange(offset: 100, length: 1, contentLength: 100))
        XCTAssertNil(AudioResourceHTTPPolicy.requestedRange(offset: 0, length: 0, contentLength: 100))
        XCTAssertNil(AudioResourceHTTPPolicy.requestedRange(
            offset: Int64.max, length: 2, contentLength: nil))
    }

    func testResponseCoversAcceptsSupersetAndRejectsDisjoint() throws {
        let requested = try XCTUnwrap(ByteRange(lower: 50, upper: 99))
        let exact = try XCTUnwrap(ByteRange(lower: 50, upper: 99))
        let superset = try XCTUnwrap(ByteRange(lower: 0, upper: 200))
        let disjoint = try XCTUnwrap(ByteRange(lower: 100, upper: 199))
        XCTAssertTrue(AudioResourceHTTPPolicy.responseCovers(requested, exact))
        XCTAssertTrue(AudioResourceHTTPPolicy.responseCovers(requested, superset))
        XCTAssertFalse(AudioResourceHTTPPolicy.responseCovers(requested, disjoint))
    }

    func testRangePlanReturnsAllCacheGapsAndCacheHit() throws {
        let requested = try XCTUnwrap(ByteRange(lower: 0, upper: 99))
        let cached = RangeSet([
            try XCTUnwrap(ByteRange(lower: 0, upper: 9)),
            try XCTUnwrap(ByteRange(lower: 20, upper: 29))
        ])
        let plan = AudioRangeRequestPlan(requested: requested, cached: cached)
        XCTAssertEqual(plan.missing, [
            try XCTUnwrap(ByteRange(lower: 10, upper: 19)),
            try XCTUnwrap(ByteRange(lower: 30, upper: 99))
        ])
        XCTAssertFalse(plan.isCacheHit)

        let hit = AudioRangeRequestPlan(
            requested: requested,
            cached: RangeSet([try XCTUnwrap(ByteRange(lower: 0, upper: 99))]))
        XCTAssertTrue(hit.isCacheHit)
        XCTAssertEqual(hit.missing, [])
    }

    // MARK: - HLS / fallback 策略

    func testHLSDetectionCoversMIMEAndExtensionButNotMP3() {
        XCTAssertTrue(AudioResourceHTTPPolicy.isHLS(
            contentType: "application/vnd.apple.mpegurl; charset=utf-8",
            url: sourceURL))
        XCTAssertTrue(AudioResourceHTTPPolicy.isHLS(
            contentType: nil,
            url: URL(string: "https://example.com/audio/index.m3u8?token=x")!))
        XCTAssertFalse(AudioResourceHTTPPolicy.isHLS(
            contentType: "audio/mpeg",
            url: sourceURL))
    }

    func testFallbackMatrixOnlyAllows5xxOrTransport() {
        XCTAssertTrue(AudioResourceHTTPPolicy.shouldFallback(statusCode: nil))
        XCTAssertTrue(AudioResourceHTTPPolicy.shouldFallback(statusCode: 500))
        XCTAssertTrue(AudioResourceHTTPPolicy.shouldFallback(statusCode: 599))
        XCTAssertFalse(AudioResourceHTTPPolicy.shouldFallback(statusCode: 400))
        XCTAssertFalse(AudioResourceHTTPPolicy.shouldFallback(statusCode: 401))
        XCTAssertFalse(AudioResourceHTTPPolicy.shouldFallback(statusCode: 403))
        XCTAssertFalse(AudioResourceHTTPPolicy.shouldFallback(statusCode: 404))

        XCTAssertTrue(AudioResourceHTTPPolicy.shouldRetry(AudioCacheResourceLoaderError.httpStatus(503)))
        XCTAssertFalse(AudioResourceHTTPPolicy.shouldRetry(AudioCacheResourceLoaderError.httpStatus(403)))
        XCTAssertFalse(AudioResourceHTTPPolicy.shouldRetry(AudioCacheResourceLoaderError.unauthorized(401)))
        XCTAssertTrue(AudioResourceHTTPPolicy.shouldRetry(AudioCacheResourceLoaderError.malformedResponse))
    }

    func testCancellationClassificationIsNotRetried() {
        XCTAssertTrue(AudioResourceHTTPPolicy.isCancellation(CancellationError()))
        XCTAssertTrue(AudioResourceHTTPPolicy.isCancellation(URLError(.cancelled)))
        XCTAssertFalse(AudioResourceHTTPPolicy.shouldRetry(CancellationError()))
        XCTAssertFalse(AudioResourceHTTPPolicy.shouldRetry(URLError(.cancelled)))
    }

    func testUnauthorizedErrorSaysMediaAccessDenied() {
        XCTAssertEqual(
            AudioCacheResourceLoaderError.unauthorized(403).errorDescription,
            "媒体访问被拒绝（HTTP 403）")
    }

    // MARK: - generation 与 single-flight

    func testGenerationGateInvalidatesOldGeneration() {
        let gate = AudioResourceGenerationGate(initialValue: 3)
        XCTAssertTrue(gate.isCurrent(3))
        XCTAssertFalse(gate.isCurrent(2))
        gate.advance(to: 4)
        XCTAssertFalse(gate.isCurrent(3))
        XCTAssertTrue(gate.isCurrent(4))
    }

    func testSingleFlightSharesSubsetRequestsOnly() async throws {
        let counter = CallCounter()
        let coordinator = AudioRangeSingleFlight { range, _ in
            await counter.increment()
            try await Task<Never, Never>.sleep(nanoseconds: 30_000_000)
            try Task.checkCancellation()
            return AudioFetchedRange(
                range: range,
                data: Data(repeating: 0x2A, count: Int(range.length)))
        }
        // [0,149] + [50,99]（子集）→ 共享 1 次。
        let bigRange = try XCTUnwrap(ByteRange(lower: 0, upper: 149))
        let subsetRange = try XCTUnwrap(ByteRange(lower: 50, upper: 99))
        let t1 = Task { try await coordinator.fetch(bigRange, preferredURL: preferredURL) }
        try await Task<Never, Never>.sleep(nanoseconds: 5_000_000)
        let t2 = Task { try await coordinator.fetch(subsetRange, preferredURL: preferredURL) }
        _ = try await t1.value
        _ = try await t2.value
        let subsetCalls = await counter.value()
        XCTAssertEqual(subsetCalls, 1, "子集请求应共享同一 flight")
    }

    func testSingleFlightDoesNotSharePartialOverlap() async throws {
        let counter = CallCounter()
        let coordinator = AudioRangeSingleFlight { range, _ in
            await counter.increment()
            try await Task<Never, Never>.sleep(nanoseconds: 30_000_000)
            try Task.checkCancellation()
            return AudioFetchedRange(
                range: range,
                data: Data(repeating: 0x2A, count: Int(range.length)))
        }
        // [0,99] + [50,149]（部分相交，互不覆盖）→ 各自 flight，2 次。
        let firstRange = try XCTUnwrap(ByteRange(lower: 0, upper: 99))
        let secondRange = try XCTUnwrap(ByteRange(lower: 50, upper: 149))
        let t1 = Task { try await coordinator.fetch(firstRange, preferredURL: preferredURL) }
        try await Task<Never, Never>.sleep(nanoseconds: 5_000_000)
        let t2 = Task { try await coordinator.fetch(secondRange, preferredURL: preferredURL) }
        _ = try await t1.value
        _ = try await t2.value
        let partialCalls = await counter.value()
        XCTAssertEqual(partialCalls, 2, "部分相交不应错误共享")
    }

    func testSingleFlightSharesIdenticalRange() async throws {
        let counter = CallCounter()
        let coordinator = AudioRangeSingleFlight { range, _ in
            await counter.increment()
            try await Task<Never, Never>.sleep(nanoseconds: 30_000_000)
            try Task.checkCancellation()
            return AudioFetchedRange(
                range: range,
                data: Data(repeating: 0x2A, count: Int(range.length)))
        }
        let range = try XCTUnwrap(ByteRange(lower: 0, upper: 99))
        let t1 = Task { try await coordinator.fetch(range, preferredURL: preferredURL) }
        try await Task<Never, Never>.sleep(nanoseconds: 5_000_000)
        let t2 = Task { try await coordinator.fetch(range, preferredURL: preferredURL) }
        _ = try await t1.value
        _ = try await t2.value
        let identicalCalls = await counter.value()
        XCTAssertEqual(identicalCalls, 1, "相同区间应共享")
    }

    func testSingleFlightSupersetSharesThenReplansGap() async throws {
        // requested 超集 flight：共享首段后调用方仍需补缺口，总网络调用 ≥2。
        let counter = CallCounter()
        let coordinator = AudioRangeSingleFlight { range, _ in
            await counter.increment()
            try await Task<Never, Never>.sleep(nanoseconds: 30_000_000)
            try Task.checkCancellation()
            return AudioFetchedRange(
                range: range,
                data: Data(repeating: 0x2A, count: Int(range.length)))
        }
        let smallRange = try XCTUnwrap(ByteRange(lower: 50, upper: 99))
        let bigRange = try XCTUnwrap(ByteRange(lower: 0, upper: 149))
        let t1 = Task { try await coordinator.fetch(smallRange, preferredURL: preferredURL) }
        try await Task<Never, Never>.sleep(nanoseconds: 5_000_000)
        let t2 = Task { try await coordinator.fetch(bigRange, preferredURL: preferredURL) }
        let r1 = try await t1.value
        let r2 = try await t2.value
        // 超集共享 flight，返回的是 flight 区间而非超集本身。
        XCTAssertEqual(r1.range, smallRange)
        XCTAssertEqual(r2.range, smallRange, "超集共享 flight 返回 flight 区间")
        // 调用方检测到缺口后补取，产生第 2 次网络调用。
        let gap = try XCTUnwrap(ByteRange(lower: 0, upper: 49))
        _ = try await coordinator.fetch(gap, preferredURL: preferredURL)
        let calls = await counter.value()
        XCTAssertGreaterThanOrEqual(calls, 2, "超集共享首段后补缺口，总调用≥2")
    }

    func testSingleFlightCancelPropagatesToUnderlyingOperation() async {
        let coordinator = AudioRangeSingleFlight { range, _ in
            try await Task<Never, Never>.sleep(nanoseconds: 1_000_000_000)
            try Task.checkCancellation()
            return AudioFetchedRange(
                range: range,
                data: Data(repeating: 0, count: Int(range.length)))
        }
        let range = ByteRange(lower: 0, upper: 9)!
        let task = Task {
            try await coordinator.fetch(range, preferredURL: preferredURL)
        }
        try? await Task<Never, Never>.sleep(nanoseconds: 5_000_000)
        coordinator.cancel()

        do {
            _ = try await task.value
            XCTFail("取消后不应返回 Range 数据")
        } catch {
            XCTAssertTrue(AudioResourceHTTPPolicy.isCancellation(error))
        }
    }

    // MARK: - 路由决策与缓存保护

    // MARK: - 保护迁移行为

    func testProtectionTransitionProtectNewKeyUnmarksOldAndMarksNew() throws {
        let old = try XCTUnwrap(AudioCacheKey(workId: 1, hash: "a/b"))
        let new = try XCTUnwrap(AudioCacheKey(workId: 2, hash: "c/d"))
        let t = AudioCacheProtectionTransition.resolve(currentProtectedKey: old, intent: .protect(new))
        XCTAssertEqual(t.unmarkKey, old, "保护新 key 须先 unmark 旧 key")
        XCTAssertEqual(t.markKey, new, "保护新 key 须 mark 新 key")
        XCTAssertTrue(t.shouldSchedule, "key 变化须调度")
    }

    func testProtectionTransitionProtectSameKeyIsNoOp() throws {
        let key = try XCTUnwrap(AudioCacheKey(workId: 1, hash: "a/b"))
        let t = AudioCacheProtectionTransition.resolve(currentProtectedKey: key, intent: .protect(key))
        XCTAssertNil(t.unmarkKey, "同 key 重播/恢复不 unmark")
        XCTAssertEqual(t.markKey, key)
        XCTAssertFalse(t.shouldSchedule, "同 key 无变化不调度（幂等，跳过 Task hop）")
    }

    func testProtectionTransitionProtectNilKeyUnmarksOld() throws {
        let old = try XCTUnwrap(AudioCacheKey(workId: 1, hash: "a/b"))
        // native/local/无 key：protect(nil) 相当于释放（不 mark 新 key）。
        let t = AudioCacheProtectionTransition.resolve(currentProtectedKey: old, intent: .protect(nil))
        XCTAssertEqual(t.unmarkKey, old, "无新 key 须 unmark 旧 key")
        XCTAssertNil(t.markKey)
        XCTAssertTrue(t.shouldSchedule)
    }

    func testProtectionTransitionReleaseUnmarksCurrent() throws {
        let key = try XCTUnwrap(AudioCacheKey(workId: 1, hash: "a/b"))
        let t = AudioCacheProtectionTransition.resolve(currentProtectedKey: key, intent: .release)
        XCTAssertEqual(t.unmarkKey, key, "release 须 unmark 当前保护 key")
        XCTAssertNil(t.markKey)
        XCTAssertTrue(t.shouldSchedule)
    }

    func testProtectionTransitionReleaseWhenNoneIsNoOp() {
        let t = AudioCacheProtectionTransition.resolve(currentProtectedKey: nil, intent: .release)
        XCTAssertNil(t.unmarkKey)
        XCTAssertNil(t.markKey)
        XCTAssertFalse(t.shouldSchedule, "无保护 key 时 release 不调度")
    }

    func testProtectionTransitionProtectFromNoneMarksNew() throws {
        let new = try XCTUnwrap(AudioCacheKey(workId: 1, hash: "a/b"))
        let t = AudioCacheProtectionTransition.resolve(currentProtectedKey: nil, intent: .protect(new))
        XCTAssertNil(t.unmarkKey, "从无保护到保护新 key 不 unmark")
        XCTAssertEqual(t.markKey, new)
        XCTAssertTrue(t.shouldSchedule)
    }

    func testRoutingDefaultsToNativeWhenCachingDisabled() {
        let key = AudioCacheKey(workId: 1, hash: "x/y")
        XCTAssertEqual(
            AudioPlaybackRouting.route(forStreamURL: sourceURL, cacheKey: key, cachingEnabled: false),
            .native)
    }

    func testRoutingUsesCustomLoaderWhenConfiguredAndKeyValid() {
        let key = AudioCacheKey(workId: 1, hash: "x/y")
        XCTAssertEqual(
            AudioPlaybackRouting.route(forStreamURL: sourceURL, cacheKey: key, cachingEnabled: true),
            .customLoader)
    }

    func testRoutingFallsBackToNativeWhenKeyMissing() {
        XCTAssertEqual(
            AudioPlaybackRouting.route(forStreamURL: sourceURL, cacheKey: nil, cachingEnabled: true),
            .native)
    }

    func testRoutingFallsBackToNativeForNonHTTP() {
        let key = AudioCacheKey(workId: 1, hash: "x/y")
        let fileURL = URL(fileURLWithPath: "/tmp/a.mp3")
        XCTAssertEqual(
            AudioPlaybackRouting.route(forStreamURL: fileURL, cacheKey: key, cachingEnabled: true),
            .native)
    }

    // MARK: - EOF 末尾与越界读取决策

    /// AVPlayer 播至末尾发起零字节 EOF 读（offset == contentLength）→ 优雅成功结束，不进分块、不抛错。
    func testEOFDecisionFinishSuccessfullyAtExactContentLength() {
        XCTAssertEqual(
            AudioResourceEOFDecision.resolve(requestedOffset: 100, contentLength: 100),
            .finishSuccessfully)
    }

    /// 偶发越界探读（offset > contentLength）→ 同样优雅成功结束，不视为错误。
    func testEOFDecisionFinishSuccessfullyBeyondContentLength() {
        XCTAssertEqual(
            AudioResourceEOFDecision.resolve(requestedOffset: 101, contentLength: 100),
            .finishSuccessfully)
    }

    /// 未到末尾（offset < contentLength）→ 正常分块解析路径。
    func testEOFDecisionResolveRangeBeforeEnd() {
        XCTAssertEqual(
            AudioResourceEOFDecision.resolve(requestedOffset: 50, contentLength: 100),
            .resolveRange)
    }

    /// contentLength 未知时无法判定末尾 → 沿用正常分块路径（不改变未知长度行为）。
    func testEOFDecisionResolveRangeWhenContentLengthUnknown() {
        XCTAssertEqual(
            AudioResourceEOFDecision.resolve(requestedOffset: 0, contentLength: nil),
            .resolveRange)
    }

    /// contentLength 已知为 0（空资源边界）→ offset 0 已 >= 0，优雅结束。
    func testEOFDecisionFinishSuccessfullyWhenContentLengthZero() {
        XCTAssertEqual(
            AudioResourceEOFDecision.resolve(requestedOffset: 0, contentLength: 0),
            .finishSuccessfully)
    }

    // MARK: - 缓存 Store 行为

    func testNoopStoreReturnsNilMissAndFalseWrite() async throws {
        let store = NoopAudioRangeCacheStore()
        let key = try XCTUnwrap(AudioCacheKey(workId: 1, hash: "x/y"))
        let range = try XCTUnwrap(ByteRange(lower: 0, upper: 9))
        let epoch = await store.currentWriteEpoch()
        XCTAssertEqual(epoch, 0)
        let manifest = try await store.manifest(for: key)
        XCTAssertNil(manifest)
        let readData = try await store.read(key: key, range: range)
        XCTAssertNil(readData)
        let written = try await store.write(
            key: key, range: range, data: Data(repeating: 0, count: 10),
            contentLength: 100, expectedEpoch: 0)
        XCTAssertFalse(written)
    }

    func testInMemoryStoreServesManifestReadAndWriteWithEpochInvalidation() async throws {
        let store = InMemoryCacheStore()
        let key = try XCTUnwrap(AudioCacheKey(workId: 1, hash: "x/y"))
        let range = try XCTUnwrap(ByteRange(lower: 0, upper: 9))
        let epoch0 = await store.currentWriteEpoch()
        let written = try await store.write(
            key: key, range: range, data: Data(repeating: 0x41, count: 10),
            contentLength: 100, expectedEpoch: epoch0)
        XCTAssertTrue(written)
        let data = try await store.read(key: key, range: range)
        XCTAssertEqual(data, Data(repeating: 0x41, count: 10))
        // 提升 epoch 后旧 epoch 写入返回 false（clear 后旧写失效）。
        await store.advanceEpoch()
        let staleWritten = try await store.write(
            key: key, range: range, data: Data(repeating: 0x42, count: 10),
            contentLength: 100, expectedEpoch: epoch0)
        XCTAssertFalse(staleWritten)
        // 未覆盖区间返回 nil（miss 不抛）。
        let uncovered = try XCTUnwrap(ByteRange(lower: 50, upper: 60))
        let uncoveredData = try await store.read(key: key, range: uncovered)
        XCTAssertNil(uncoveredData)
    }

    // MARK: - 并发捕获写入 epoch

    func testConcurrentCaptureCallsStoreOnceAndReturnsSameEpoch() async throws {
        // 两个并发 capture 共享单飞 Task，store.currentWriteEpoch 只被调用一次，得到相同 epoch。
        let store = CountingEpochStore(initialEpoch: 42)
        let loader = AudioCacheResourceLoader(
            sourceURL: sourceURL,
            cacheKey: try XCTUnwrap(AudioCacheKey(workId: 1, hash: "x/y")),
            generation: 1,
            generationGate: AudioResourceGenerationGate(initialValue: 1),
            cacheStore: store,
            resolver: .default,
            httpClient: nil,
            onNativeFallback: nil)
        let t1 = Task { await loader.captureEpochIfNeeded() }
        let t2 = Task { await loader.captureEpochIfNeeded() }
        let (e1, e2) = try await (t1.value, t2.value)
        XCTAssertEqual(e1, 42)
        XCTAssertEqual(e2, 42)
        let calls = await store.epochCallCount
        XCTAssertEqual(calls, 1, "并发 capture 只调用 store 一次")
    }

    func testEpochStaleAfterAdvanceReturnsFalseWrite() async throws {
        // 捕获后 advanceEpoch，旧 epoch 写入返回 false（clear 后旧写不复活缓存）。
        let store = InMemoryCacheStore()
        let loader = AudioCacheResourceLoader(
            sourceURL: sourceURL,
            cacheKey: try XCTUnwrap(AudioCacheKey(workId: 1, hash: "x/y")),
            generation: 1,
            generationGate: AudioResourceGenerationGate(initialValue: 1),
            cacheStore: store,
            resolver: .default,
            httpClient: nil,
            onNativeFallback: nil)
        let captured = await loader.captureEpochIfNeeded()
        await store.advanceEpoch()
        let key = try XCTUnwrap(AudioCacheKey(workId: 1, hash: "x/y"))
        let range = try XCTUnwrap(ByteRange(lower: 0, upper: 3))
        let written = try await store.write(
            key: key, range: range, data: Data(repeating: 0, count: 4),
            contentLength: 100, expectedEpoch: captured)
        XCTAssertFalse(written, "旧 epoch 写入应被拒绝")
    }

    func testCancelDoesNotHangCapture() async throws {
        // cancel 后 capture 不挂起也不新建 store 读取；未捕获时返回 0（调用方 ensureUsable 阻止写）。
        let store = CountingEpochStore(initialEpoch: 7)
        let loader = AudioCacheResourceLoader(
            sourceURL: sourceURL,
            cacheKey: try XCTUnwrap(AudioCacheKey(workId: 1, hash: "x/y")),
            generation: 1,
            generationGate: AudioResourceGenerationGate(initialValue: 1),
            cacheStore: store,
            resolver: .default,
            httpClient: nil,
            onNativeFallback: nil)
        loader.cancel()
        let value = await loader.captureEpochIfNeeded()
        XCTAssertEqual(value, 0, "cancel 后未捕获应返回 0，不读 store")
        let calls = await store.epochCallCount
        XCTAssertEqual(calls, 0, "cancel 后不得再次调用 store")
    }

    func testCancelThenReleaseStaleTaskDoesNotCommit() async throws {
        // 旧 task 挂起 → cancel → store epoch 推进 → 释放旧 task，旧值不提交。
        let store = HangingEpochStore()
        let loader = AudioCacheResourceLoader(
            sourceURL: sourceURL,
            cacheKey: try XCTUnwrap(AudioCacheKey(workId: 1, hash: "x/y")),
            generation: 1,
            generationGate: AudioResourceGenerationGate(initialValue: 1),
            cacheStore: store,
            resolver: .default,
            httpClient: nil,
            onNativeFallback: nil)
        let t1 = Task { await loader.captureEpochIfNeeded() }
        // 等待 store 调用已挂起（count==1 且 continuation 已登记）。
        var waited = 0
        while await store.epochCallCount < 1 {
            try await Task<Never, Never>.sleep(nanoseconds: 1_000_000)
            waited += 1
            if waited > 1000 { XCTFail("store 未被调用"); break }
        }
        loader.cancel()
        // 释放旧 task，模拟 store 返回一个新 epoch（200）。
        store.release(200)
        let value = try await t1.value
        XCTAssertEqual(value, 0, "cancel 后旧 task 完成不应提交 stale epoch")
        let callsAfterCancel = await store.epochCallCount
        XCTAssertEqual(callsAfterCancel, 1, "cancel 后不得再次调用 store")
        // cancel 后再次 capture 仍不读 store，返回 0。
        let again = await loader.captureEpochIfNeeded()
        XCTAssertEqual(again, 0)
        let callsFinal = await store.epochCallCount
        XCTAssertEqual(callsFinal, 1)
    }

    // MARK: - 取消后的缓存写入防护

    /// 验证取消后，即使 epoch 查询迟到，旧 loader 也不会写入缓存。
    func testWriteCachedRangeAfterCancelDoesNotInvokeStoreWrite() async throws {
        let store = HangingWriteCountingStore()
        let loader = AudioCacheResourceLoader(
            sourceURL: sourceURL,
            cacheKey: try XCTUnwrap(AudioCacheKey(workId: 1, hash: "x/y")),
            generation: 1,
            generationGate: AudioResourceGenerationGate(initialValue: 1),
            cacheStore: store,
            resolver: .default,
            httpClient: nil,
            onNativeFallback: nil)
        let range = try XCTUnwrap(ByteRange(lower: 0, upper: 3))
        let t = Task {
            await loader.writeCachedRange(range, data: Data(count: 4), contentLength: 100)
        }
        // 等待 store.currentWriteEpoch 已挂起。
        var waited = 0
        while await store.epochCallCount < 1 {
            try await Task<Never, Never>.sleep(nanoseconds: 1_000_000)
            waited += 1
            if waited > 1000 { XCTFail("store 未被调用"); break }
        }
        loader.cancel()
        // 释放挂起的 epoch（模拟 store 返回），旧 task 完成但 ensureUsable 阻止写。
        store.release(200)
        await t.value
        let writes = await store.writeCallCount
        XCTAssertEqual(writes, 0, "cancel 后不得调用 store.write（ensureUsable 阻止迟到写）")
    }

    /// 未取消时缓存区间正常写入。
    func testWriteCachedRangeWritesWhenNotCancelled() async throws {
        let store = InMemoryCacheStore()
        let loader = AudioCacheResourceLoader(
            sourceURL: sourceURL,
            cacheKey: try XCTUnwrap(AudioCacheKey(workId: 1, hash: "x/y")),
            generation: 1,
            generationGate: AudioResourceGenerationGate(initialValue: 1),
            cacheStore: store,
            resolver: .default,
            httpClient: nil,
            onNativeFallback: nil)
        let range = try XCTUnwrap(ByteRange(lower: 0, upper: 3))
        await loader.writeCachedRange(range, data: Data(repeating: 0xAB, count: 4), contentLength: 100)
        // 未取消时，写入区间应出现在缓存清单中。
        let manifest = try await store.manifest(for: try XCTUnwrap(AudioCacheKey(workId: 1, hash: "x/y")))
        XCTAssertNotNil(manifest, "未 cancel 时 writeCachedRange 应写入缓存")
        XCTAssertEqual(manifest?.cachedBytes, 4)
    }

    // MARK: - HTTP client

    override func setUp() async throws {
        try await super.setUp()
        AC3MockURLProtocol.clear()
    }

    override func tearDown() async throws {
        AC3MockURLProtocol.clear()
        try await super.tearDown()
    }

    func testHTTPClientSendsRangeUARefererHeaders() async throws {
        let url = URL(string: "https://api.asmr.one/api/media/stream/1/2")!
        AC3MockURLProtocol.responder = { _ in
            AC3MockURLProtocol.MockResponse(
                statusCode: 206, body: Data([0x00]),
                headers: ["Content-Range": "bytes 0-0/100", "Content-Length": "1"])
        }
        let client = AudioCacheHTTPClient(session: makeMockSession())
        let response = try await client.fetch(url: url, range: ByteRange(lower: 0, upper: 0)!)
        let request = try XCTUnwrap(AC3MockURLProtocol.lastRequest)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Range"), "bytes=0-0")
        XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), AudioCacheHTTPHeaders.userAgent)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Referer"), AudioCacheHTTPHeaders.referer)
        XCTAssertEqual(response.statusCode, 206)
        XCTAssertEqual(response.contentRange, "bytes 0-0/100")
        XCTAssertEqual(response.contentLength, 1)
        XCTAssertEqual(response.data.count, 1)
    }

    func testHTTPClientSurfacesStatusCodesWithoutFallbackDecision() async throws {
        let url = URL(string: "https://api.asmr.one/api/media/stream/1/2")!
        let statuses: [Int] = [200, 206, 401, 403, 404, 500]
        for status in statuses {
            AC3MockURLProtocol.responder = { _ in
                AC3MockURLProtocol.MockResponse(statusCode: status, body: Data(), headers: [:])
            }
            let client = AudioCacheHTTPClient(session: makeMockSession())
            let response = try await client.fetch(url: url, range: ByteRange(lower: 0, upper: 0)!)
            // 客户端只返回状态码，fallback 决策由 loader/probe 负责。
            XCTAssertEqual(response.statusCode, status)
        }
    }

    // MARK: - 重定向时保留请求头

    func testRedirectPolicyPreservesRangeAndReappliesUAReferer() throws {
        var original = URLRequest(url: URL(string: "https://api.asmr.one/stream/1/2")!)
        original.setValue("bytes=50-99", forHTTPHeaderField: "Range")
        AudioCacheHTTPHeaders.apply(to: &original)

        let redirectResponse = HTTPURLResponse(
            url: original.url!, statusCode: 302, httpVersion: "HTTP/1.1",
            headerFields: ["Location": "https://cdn.example.com/signed/audio.mp3?token=x"])!
        var newRequest = URLRequest(url: URL(string: "https://cdn.example.com/signed/audio.mp3?token=x")!)
        // 模拟系统重定向可能丢失 Range 的情形：新请求不带 Range。
        newRequest.setValue(nil, forHTTPHeaderField: "Range")

        let resolved = AudioCacheRedirectPolicy.resolve(
            originalRequest: original, response: redirectResponse, newRequest: newRequest)
        XCTAssertEqual(resolved.value(forHTTPHeaderField: "Range"), "bytes=50-99")
        XCTAssertEqual(resolved.value(forHTTPHeaderField: "User-Agent"), AudioCacheHTTPHeaders.userAgent)
        XCTAssertEqual(resolved.value(forHTTPHeaderField: "Referer"), AudioCacheHTTPHeaders.referer)
    }

    // MARK: - 分块规划与内存约束

    func testChunkPlanSplitsAllDataToEndIntoBoundedChunks() throws {
        // 约 70 MB 的资源应拆成不超过 1 MiB 的连续分块。
        let total: Int64 = 70_108_481
        let maxChunk: Int64 = 1 * 1024 * 1024
        let chunks = AudioResourceHTTPPolicy.chunkPlan(
            offset: 0, length: total, contentLength: total, maxChunk: maxChunk)
        XCTAssertEqual(chunks.first?.lower, 0)
        XCTAssertEqual(chunks.last?.upper, total - 1)
        XCTAssertTrue(chunks.allSatisfy { $0.length <= maxChunk })
        // 连续无缺口无重叠。
        for i in 1..<chunks.count {
            XCTAssertEqual(chunks[i - 1].upper + 1, chunks[i].lower)
        }
        // 总长度等于资源长度。
        let sum = chunks.reduce(Int64(0)) { $0 + $1.length }
        XCTAssertEqual(sum, total)
    }

    func testChunkPlanSplitsRegularLargeRequest() throws {
        // 普通 3MiB 请求拆成 3 个 1MiB chunk。
        let maxChunk: Int64 = 1 * 1024 * 1024
        let chunks = AudioResourceHTTPPolicy.chunkPlan(
            offset: 0, length: 3 * 1024 * 1024, contentLength: nil, maxChunk: maxChunk)
        XCTAssertEqual(chunks.count, 3)
        XCTAssertTrue(chunks.allSatisfy { $0.length == maxChunk })
        for i in 1..<chunks.count {
            XCTAssertEqual(chunks[i - 1].upper + 1, chunks[i].lower)
        }
    }

    func testChunkPlanClampsToContentLength() throws {
        // requestedLength 超过资源末尾时裁剪到 contentLength-1。
        let chunks = AudioResourceHTTPPolicy.chunkPlan(
            offset: 0, length: 10_000, contentLength: 100, maxChunk: 1 * 1024 * 1024)
        XCTAssertEqual(chunks.count, 1)
        XCTAssertEqual(chunks.first?.upper, 99)
    }

    func testChunkPlanDoesNotOverflowAtInt64Boundary() throws {
        // offset 接近 Int64.max 时不溢出。
        let nearMax = Int64.max - 10
        let chunks = AudioResourceHTTPPolicy.chunkPlan(
            offset: nearMax, length: 100, contentLength: nil, maxChunk: 1 * 1024 * 1024)
        XCTAssertEqual(chunks.count, 1)
        XCTAssertEqual(chunks.first?.lower, nearMax)
        XCTAssertEqual(chunks.first?.upper, Int64.max)
    }

    func testChunkPlanRejectsInvalidInput() throws {
        XCTAssertTrue(AudioResourceHTTPPolicy.chunkPlan(offset: -1, length: 10, contentLength: nil, maxChunk: 1024).isEmpty)
        XCTAssertTrue(AudioResourceHTTPPolicy.chunkPlan(offset: 0, length: 0, contentLength: nil, maxChunk: 1024).isEmpty)
        XCTAssertTrue(AudioResourceHTTPPolicy.chunkPlan(offset: 0, length: 10, contentLength: nil, maxChunk: 0).isEmpty)
        // offset 超过 contentLength 返回空。
        XCTAssertTrue(AudioResourceHTTPPolicy.chunkPlan(offset: 200, length: 10, contentLength: 100, maxChunk: 1024).isEmpty)
    }

    // MARK: - 内存上限

    func testTrimmedSegmentsEvictsLeastRecentlyUsedUntilUnderCap() throws {
        let cap: Int64 = 10
        let segs = [
            (range: try XCTUnwrap(ByteRange(lower: 12, upper: 15)), data: Data(repeating: 0, count: 4)),
            (range: try XCTUnwrap(ByteRange(lower: 4, upper: 7)), data: Data(repeating: 0, count: 4)),
            (range: try XCTUnwrap(ByteRange(lower: 8, upper: 11)), data: Data(repeating: 0, count: 4))
        ]
        let trimmed = AudioResourceHTTPPolicy.trimmedSegments(segs, maxBytes: cap)
        // 数组按访问先后排列，最老的高偏移片段被淘汰，与 offset 大小无关。
        XCTAssertEqual(trimmed.count, 2)
        XCTAssertEqual(trimmed.first?.range.lower, 4)
    }

    func testTrimmedSegmentsDropsOversizedSingleSegment() throws {
        // 单段超过上限时不保留超限单段，淘汰到空，内存窗口真实 ≤ maxBytes。
        let cap: Int64 = 1
        let segs = [
            (range: try XCTUnwrap(ByteRange(lower: 0, upper: 9)), data: Data(repeating: 0, count: 10))
        ]
        let trimmed = AudioResourceHTTPPolicy.trimmedSegments(segs, maxBytes: cap)
        XCTAssertEqual(trimmed.count, 0)
    }

    func testTrimmedSegmentsReturnsEmptyForNonPositiveCap() throws {
        let segs = [
            (range: try XCTUnwrap(ByteRange(lower: 0, upper: 3)), data: Data(repeating: 0, count: 4))
        ]
        XCTAssertEqual(AudioResourceHTTPPolicy.trimmedSegments(segs, maxBytes: 0).count, 0)
        XCTAssertEqual(AudioResourceHTTPPolicy.trimmedSegments(segs, maxBytes: -1).count, 0)
    }

    func testTrimmedSegmentsTotalNeverExceedsCap() throws {
        // 多个片段总量远超 cap，裁剪后保留片段总量必须 ≤ cap。
        let cap: Int64 = 8
        let segs: [(range: ByteRange, data: Data)] = try (0..<6).map { i in
            let lower = Int64(i) * 4
            let range = try XCTUnwrap(ByteRange(lower: lower, upper: lower + 3))
            return (range: range, data: Data(repeating: 0, count: 4))
        }
        let trimmed = AudioResourceHTTPPolicy.trimmedSegments(segs, maxBytes: cap)
        let total = trimmed.reduce(Int64(0)) { $0 + Int64($1.data.count) }
        XCTAssertLessThanOrEqual(total, cap)
    }

    // MARK: - 辅助

    private func makeMockSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AC3MockURLProtocol.self]
        return URLSession(configuration: config)
    }

    private actor CallCounter {
        private var count = 0
        func increment() { count += 1 }
        func value() -> Int { count }
    }
}

// MARK: - 内存测试用 store 与 mock URLProtocol

/// 计数 epoch store：记录 currentWriteEpoch 调用次数，验证并发 capture 单飞语义。
final class CountingEpochStore: AudioRangeCacheStore, @unchecked Sendable {
    private let lock = NSLock()
    private let _epoch: UInt64
    private var _callCount = 0

    init(initialEpoch: UInt64) { _epoch = initialEpoch }

    var epochCallCount: Int {
        get async {
            lock.lock(); defer { lock.unlock() }
            return _callCount
        }
    }

    func currentWriteEpoch() async -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        _callCount += 1
        return _epoch
    }

    func manifest(for key: AudioCacheKey) async throws -> AudioCacheManifest? { nil }
    func read(key: AudioCacheKey, range: ByteRange) async throws -> Data? { nil }
    func write(key: AudioCacheKey, range: ByteRange, data: Data, contentLength: Int64, expectedEpoch: UInt64) async throws -> Bool { false }
}

/// 挂起式 epoch store：currentWriteEpoch 阻塞直到 release(value)，用于确定性验证
/// cancel 与旧 task 完成的竞态。仅被单飞调用一次。
final class HangingEpochStore: AudioRangeCacheStore, @unchecked Sendable {
    private let lock = NSLock()
    private var _callCount = 0
    private var continuation: CheckedContinuation<UInt64, Never>?

    var epochCallCount: Int {
        get async {
            lock.lock(); defer { lock.unlock() }
            return _callCount
        }
    }

    func currentWriteEpoch() async -> UInt64 {
        await withCheckedContinuation { c in
            lock.lock()
            _callCount += 1
            continuation = c
            lock.unlock()
        }
    }

    func release(_ value: UInt64) {
        lock.lock()
        let c = continuation
        continuation = nil
        lock.unlock()
        c?.resume(returning: value)
    }

    func manifest(for key: AudioCacheKey) async throws -> AudioCacheManifest? { nil }
    func read(key: AudioCacheKey, range: ByteRange) async throws -> Data? { nil }
    func write(key: AudioCacheKey, range: ByteRange, data: Data, contentLength: Int64, expectedEpoch: UInt64) async throws -> Bool { false }
}

/// 挂起 epoch 查询并记录写入次数，用于验证取消后不会提交缓存数据。
final class HangingWriteCountingStore: AudioRangeCacheStore, @unchecked Sendable {
    private let lock = NSLock()
    private var _epochCallCount = 0
    private var _writeCount = 0
    private var continuation: CheckedContinuation<UInt64, Never>?

    var epochCallCount: Int {
        get async { lock.lock(); defer { lock.unlock() }; return _epochCallCount }
    }
    var writeCallCount: Int {
        get async { lock.lock(); defer { lock.unlock() }; return _writeCount }
    }

    func currentWriteEpoch() async -> UInt64 {
        await withCheckedContinuation { c in
            lock.lock()
            _epochCallCount += 1
            continuation = c
            lock.unlock()
        }
    }

    func release(_ value: UInt64) {
        lock.lock()
        let c = continuation
        continuation = nil
        lock.unlock()
        c?.resume(returning: value)
    }

    func manifest(for key: AudioCacheKey) async throws -> AudioCacheManifest? { nil }
    func read(key: AudioCacheKey, range: ByteRange) async throws -> Data? { nil }
    func write(key: AudioCacheKey, range: ByteRange, data: Data, contentLength: Int64, expectedEpoch: UInt64) async throws -> Bool {
        lock.lock()
        _writeCount += 1
        lock.unlock()
        return false
    }
}

/// 内存测试用最小 store：实现 manifest/read/write/epoch，验证 epoch 失效语义。
final class InMemoryCacheStore: AudioRangeCacheStore, @unchecked Sendable {
    private let lock = NSLock()
    private var manifests: [AudioCacheKey: AudioCacheManifest] = [:]
    private var bytes: [AudioCacheKey: [Int64: UInt8]] = [:]
    private var epoch: UInt64 = 1

    func currentWriteEpoch() async -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        return epoch
    }

    func advanceEpoch() async {
        lock.lock(); defer { lock.unlock() }
        epoch &+= 1
    }

    func manifest(for key: AudioCacheKey) async throws -> AudioCacheManifest? {
        lock.lock(); defer { lock.unlock() }
        return manifests[key]
    }

    func read(key: AudioCacheKey, range: ByteRange) async throws -> Data? {
        lock.lock(); defer { lock.unlock() }
        guard let manifest = manifests[key], manifest.cachedRanges.covers(range) else { return nil }
        var data = Data(count: Int(range.length))
        for i in 0..<Int(range.length) {
            let pos = range.lower + Int64(i)
            data[i] = bytes[key]?[pos] ?? 0
        }
        return data
    }

    func write(key: AudioCacheKey, range: ByteRange, data: Data, contentLength: Int64, expectedEpoch: UInt64) async throws -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard epoch == expectedEpoch else { return false }
        guard Int64(data.count) == range.length else { return false }
        var map = bytes[key] ?? [:]
        for (i, byte) in data.enumerated() {
            map[range.lower + Int64(i)] = byte
        }
        bytes[key] = map
        let existing = manifests[key]
        let merged = (existing?.cachedRanges ?? RangeSet.empty).inserting(range)
        manifests[key] = AudioCacheManifest(
            key: key, contentLength: contentLength, cachedRanges: merged,
            createdAt: existing?.createdAt ?? Date(timeIntervalSince1970: 0),
            lastAccessedAt: Date(timeIntervalSince1970: 0),
            isUserRetained: false)
        return true
    }
}

/// 测试专用 URLProtocol mock，根据请求返回配置的响应。
final class AC3MockURLProtocol: URLProtocol, @unchecked Sendable {
    struct MockResponse: Sendable {
        let statusCode: Int
        let body: Data
        let headers: [String: String]
    }

    private static let lock = NSLock()
    private static var _responder: (@Sendable (URLRequest) throws -> MockResponse)?
    private static var _lastRequest: URLRequest?

    static var lastRequest: URLRequest? {
        lock.lock(); defer { lock.unlock() }
        return _lastRequest
    }

    static var responder: @Sendable (URLRequest) throws -> MockResponse {
        get {
            lock.lock(); defer { lock.unlock() }
            return _responder ?? { _ in MockResponse(statusCode: 404, body: Data(), headers: [:]) }
        }
        set {
            lock.lock(); defer { lock.unlock() }
            _responder = newValue
        }
    }

    static func clear() {
        lock.lock(); defer { lock.unlock() }
        _responder = nil
        _lastRequest = nil
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock()
        Self._lastRequest = request
        Self.lock.unlock()
        do {
            let mock = try Self.responder(request)
            let response = HTTPURLResponse(
                url: request.url!, statusCode: mock.statusCode,
                httpVersion: "HTTP/1.1", headerFields: mock.headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: mock.body)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
    override func stopLoading() {}
}

// MARK: - 缓存保护迁移协调器集成测试
/// 验证串行迁移释放旧 key；使用真实维护协调器和临时目录，等待迁移链完成后断言保护集。

@MainActor
final class AudioCacheProtectionCoordinatorTests: XCTestCase {

    private var tempRoots: [URL] = []
    private let tempRootsLock = NSLock()

    override func tearDown() {
        let fm = FileManager.default
        tempRootsLock.lock()
        let roots = tempRoots
        tempRoots.removeAll()
        tempRootsLock.unlock()
        for root in roots { try? fm.removeItem(at: root) }
        super.tearDown()
    }

    private func makeTempDir() throws -> URL {
        let base = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("NeiroProtectionCoord-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        tempRootsLock.lock()
        tempRoots.append(base)
        tempRootsLock.unlock()
        return base
    }

    private func makeKey(_ id: Int) -> AudioCacheKey {
        AudioCacheKey(workId: id, hash: "100/200")!
    }

    /// 构造真实 maintenance（独立 UserDefaults suite + 临时缓存目录 + 充裕可用空间）。
    private func makeMaintenance() throws -> AudioCacheMaintenance {
        let root = try makeTempDir()
        let cache = AudioDiskCache.makeForTesting(
            rootURL: root, availabilityProvider: { 1_000_000_000 })
        let suite = UserDefaults(suiteName: "NeiroProtectionCoord-\(UUID().uuidString)")!
        let settings = AudioCacheSettings(defaults: suite)
        return AudioCacheMaintenance(cache: cache, settings: settings)
    }

    /// old A → new B：最终 protected 仅 B（A 被 unmark）。
    func testProtectionCoordinatorMigrateAToBLeavesOnlyB() async throws {
        let maintenance = try makeMaintenance()
        let coord = AudioCacheProtectionCoordinator(maintenance: maintenance)
        let a = makeKey(1)
        let b = makeKey(2)
        coord.migrate(to: a)
        coord.migrate(to: b)
        await coord.flushPendingMigrations()
        XCTAssertEqual(maintenance.protectedKeys, [b], "A→B 后仅 B 受保护，A 须 unmark")
        XCTAssertEqual(coord.currentProtectedKey, b)
    }

    /// A → nil：最终 protected 为空（A 被 unmark）。
    func testProtectionCoordinatorMigrateAToNilLeavesEmpty() async throws {
        let maintenance = try makeMaintenance()
        let coord = AudioCacheProtectionCoordinator(maintenance: maintenance)
        let a = makeKey(1)
        coord.migrate(to: a)
        coord.migrate(to: nil)
        await coord.flushPendingMigrations()
        XCTAssertTrue(maintenance.protectedKeys.isEmpty, "A→nil 后保护集须空")
        XCTAssertNil(coord.currentProtectedKey)
    }

    /// 快速 A→B→C：最终仅 C，A/B 均 unmark（串行链不丢事件）。
    func testProtectionCoordinatorRapidAToBToCLeavesOnlyCAndUnmarksAB() async throws {
        let maintenance = try makeMaintenance()
        let coord = AudioCacheProtectionCoordinator(maintenance: maintenance)
        let a = makeKey(1)
        let b = makeKey(2)
        let c = makeKey(3)
        coord.migrate(to: a)
        coord.migrate(to: b)
        coord.migrate(to: c)
        await coord.flushPendingMigrations()
        XCTAssertEqual(maintenance.protectedKeys, [c], "A→B→C 后仅 C 受保护")
        XCTAssertFalse(maintenance.protectedKeys.contains(a), "A 须被 unmark")
        XCTAssertFalse(maintenance.protectedKeys.contains(b), "B 须被 unmark")
        XCTAssertEqual(coord.currentProtectedKey, c)
    }

    /// A → A：no-op，不调度（protectedKeys 仍仅 A）。
    func testProtectionCoordinatorMigrateSameKeyIsNoOp() async throws {
        let maintenance = try makeMaintenance()
        let coord = AudioCacheProtectionCoordinator(maintenance: maintenance)
        let a = makeKey(1)
        coord.migrate(to: a)
        await coord.flushPendingMigrations()
        XCTAssertEqual(maintenance.protectedKeys, [a])
        coord.migrate(to: a)
        await coord.flushPendingMigrations()
        XCTAssertEqual(maintenance.protectedKeys, [a], "同 key 迁移 no-op，保护集不变")
    }

    /// 无效地址在旧 A 时 → nil：最终空（旧 A 被释放，模拟 loadAndPlay 无效地址路径）。
    func testProtectionCoordinatorMigrateNilFromOldAReleasesA() async throws {
        let maintenance = try makeMaintenance()
        let coord = AudioCacheProtectionCoordinator(maintenance: maintenance)
        let a = makeKey(1)
        coord.migrate(to: a)
        await coord.flushPendingMigrations()
        XCTAssertEqual(maintenance.protectedKeys, [a])
        coord.migrate(to: nil)
        await coord.flushPendingMigrations()
        XCTAssertTrue(maintenance.protectedKeys.isEmpty, "旧 A 时迁移到 nil 须释放 A，保护集空")
        XCTAssertNil(coord.currentProtectedKey)
    }
}
