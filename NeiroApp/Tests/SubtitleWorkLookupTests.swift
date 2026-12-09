import XCTest
@testable import Neiro

@MainActor
final class SubtitleWorkLookupTests: XCTestCase {
    func testSearchExpressionFormatsCompleteRJAndPreservesManualQueries() {
        XCTAssertEqual(SubtitleWorkLookup.searchExpression(for: "RJ00060049"), "RJ060049")
        XCTAssertEqual(SubtitleWorkLookup.searchExpression(for: " rj060049 "), "RJ060049")
        XCTAssertEqual(SubtitleWorkLookup.searchExpression(for: "RJ01612762"), "RJ01612762")
        for query in ["作品名称", "$tag:ASMR$ \"RJ00060049\"", "RJ00060049 RJ00061234"] {
            XCTAssertEqual(SubtitleWorkLookup.searchExpression(for: query), query)
        }
    }

    func testProductionDirectLookupUsesCatalogueNumberAndVerifiesSourceID() async throws {
        for (workID, sourceID) in [(60049, "RJ060049"), (1612762, "RJ01612762")] {
            let env = try await environment(workCount: 1, firstWorkID: workID)
            defer { try? FileManager.default.removeItem(at: env.root) }
            let token = UUID().uuidString
            defer { APIClientRoutingMockURLProtocol.clear(token: token) }
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [APIClientRoutingMockURLProtocol.self]
            configuration.httpAdditionalHeaders = ["X-Test-Token": token]
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel() }
            let host = "subtitle-lookup.test"
            let data = try JSONSerialization.data(withJSONObject: [
                "id": workID, "source_id": sourceID, "title": "Synthetic work"
            ])
            APIClientRoutingMockURLProtocol.setResponse(.init(body: data), forHost: host, token: token)
            let api = AsmrAPI(client: APIClient(baseURL: try XCTUnwrap(URL(string: "https://\(host)")),
                                              session: session))

            let issues = await SubtitleWorkLookup.resolvePending(in: env.store, api: api, policy: policy())

            XCTAssertTrue(issues.isEmpty)
            XCTAssertEqual(APIClientRoutingMockURLProtocol.requestLog(token: token).map(\.path),
                           ["/api/work/\(workID)"])
            let group = try XCTUnwrap(env.store.snapshot.groups.first)
            XCTAssertEqual(group.detectedSourceID, SubtitleRJ.normalized(sourceID))
            XCTAssertEqual(group.resolvedWork?.sourceID, sourceID)
            XCTAssertEqual(group.resolvedWork?.workID, workID)
            XCTAssertTrue(APIClientRoutingMockURLProtocol.assertNoActive(token: token))
        }
    }

    func testProductionAuthoritativeNotFoundMarksNegativeCache() async throws {
        let env = try await environment(workCount: 1, firstWorkID: 60049)
        defer { try? FileManager.default.removeItem(at: env.root) }
        let token = UUID().uuidString
        defer { SubtitleLookupPathMockURLProtocol.clear(token: token) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SubtitleLookupPathMockURLProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Test-Token": token]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let host = "subtitle-lookup.test"
        SubtitleLookupPathMockURLProtocol.setResponse(statusCode: 404, body: Data(), path: "/api/work/60049", token: token)
        let emptySearch = try JSONSerialization.data(withJSONObject: [
            "works": [],
            "pagination": ["currentPage": 1, "pageSize": 100, "totalCount": 0]
        ])
        SubtitleLookupPathMockURLProtocol.setResponse(statusCode: 200, body: emptySearch, path: "/api/search/RJ060049", token: token)
        let api = AsmrAPI(client: APIClient(baseURL: try XCTUnwrap(URL(string: "https://\(host)")),
                                          session: session))

        let issues = await SubtitleWorkLookup.resolvePending(in: env.store, api: api, policy: policy())

        XCTAssertEqual(SubtitleLookupPathMockURLProtocol.paths(token: token),
                       ["/api/work/60049", "/api/search/RJ060049"], "直查 404 后回落 RJ 搜索，搜索仍为空才标记未收录")
        let expectedMissIssue = String(
            format: NeiroLocalization.string("%lld 个作品未在目录中找到，已跳过，可重试或手动关联。"),
            1
        )
        XCTAssertTrue(issues.contains(expectedMissIssue))
        let group = try XCTUnwrap(env.store.snapshot.groups.first)
        XCTAssertTrue(group.lookupMissed)
        XCTAssertNil(group.resolvedWork)
    }

    func testDirectNotFoundFallsBackToPaddedRJSearchAndVerifiesWork() async throws {
        let env = try await environment(workCount: 1, firstWorkID: 910001)
        defer { try? FileManager.default.removeItem(at: env.root) }
        let token = UUID().uuidString
        defer { SubtitleLookupPathMockURLProtocol.clear(token: token) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SubtitleLookupPathMockURLProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Test-Token": token]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let host = "subtitle-lookup-fallback.test"
        SubtitleLookupPathMockURLProtocol.setResponse(statusCode: 404, body: Data(), path: "/api/work/910001", token: token)
        let searchBody = try JSONSerialization.data(withJSONObject: [
            "works": [["id": 100910001, "source_id": "RJ910001", "title": "Fallback RJ910001"]],
            "pagination": ["currentPage": 1, "pageSize": 100, "totalCount": 1]
        ])
        SubtitleLookupPathMockURLProtocol.setResponse(statusCode: 200, body: searchBody, path: "/api/search/RJ910001", token: token)
        let api = AsmrAPI(client: APIClient(baseURL: try XCTUnwrap(URL(string: "https://\(host)")),
                                          session: session))

        let issues = await SubtitleWorkLookup.resolvePending(in: env.store, api: api, policy: policy())

        XCTAssertTrue(issues.isEmpty)
        XCTAssertEqual(SubtitleLookupPathMockURLProtocol.paths(token: token),
                       ["/api/work/910001", "/api/search/RJ910001"])
        let group = try XCTUnwrap(env.store.snapshot.groups.first)
        XCTAssertEqual(group.resolvedWork?.workID, 100910001)
        XCTAssertEqual(group.resolvedWork?.sourceID, "RJ910001")
        XCTAssertFalse(group.lookupMissed)
    }

    func testAdaptivePacingAcceleratesAfterSuccessWithoutCrossingItsFloor() async throws {
        let workCount = 668
        let env = try await environment(workCount: workCount)
        defer { try? FileManager.default.removeItem(at: env.root) }
        let clock = TestClock()
        var configured = policy(clock: clock, interval: 0.2)
        configured.initialRequestInterval = 0.5
        var starts: [Date] = []

        let issues = await SubtitleWorkLookup.resolvePending(in: env.store, policy: configured) { identifier in
            starts.append(clock.now)
            return self.page(for: identifier)
        }

        XCTAssertTrue(issues.isEmpty)
        XCTAssertEqual(starts.count, workCount)
        let intervals = zip(starts, starts.dropFirst()).map { $0.1.timeIntervalSince($0.0) }
        for interval in intervals.prefix(7) { XCTAssertEqual(interval, 0.5, accuracy: 0.00001) }
        XCTAssertEqual(intervals[7], 0.4, accuracy: 0.00001)
        XCTAssertTrue(intervals.allSatisfy { $0 >= 0.2 - 0.00001 })
        XCTAssertEqual(try XCTUnwrap(intervals.last), 0.2, accuracy: 0.00001)
        let elapsed = try XCTUnwrap(starts.last).timeIntervalSince(starts[0])
        let fixedElapsed = Double(workCount - 1) * 0.5
        XCTAssertEqual(elapsed, 138.5464, accuracy: 0.001)
        XCTAssertLessThan(elapsed, fixedElapsed * 0.42)
        XCTAssertEqual(env.store.snapshot.verifiedWorks.count, workCount)
        print("SUBTITLE_SCALE lookup_requests=\(workCount) adaptive_schedule_seconds=\(elapsed) fixed_schedule_seconds=\(fixedElapsed)")
    }

    func testAdaptivePacingSharesRetryAfterAndDoesNotAccelerateAgainAfterRateLimit() async throws {
        let env = try await environment(workCount: 40)
        defer { try? FileManager.default.removeItem(at: env.root) }
        let clock = TestClock()
        var configured = policy(clock: clock, interval: 0.2, concurrency: 3)
        configured.initialRequestInterval = 0.5
        var starts: [Date] = []
        var retryAfter: Date?

        let issues = await SubtitleWorkLookup.resolvePending(in: env.store, policy: configured) { identifier in
            starts.append(clock.now)
            if starts.count == 10 {
                retryAfter = clock.now.addingTimeInterval(12)
                throw AsmrAPIError.rateLimited(retryAfter: retryAfter)
            }
            return self.page(for: identifier)
        }

        XCTAssertTrue(issues.isEmpty)
        XCTAssertEqual(starts.count, 41)
        let deadline = try XCTUnwrap(retryAfter)
        XCTAssertTrue(starts.dropFirst(10).allSatisfy { $0 >= deadline })
        for pair in zip(starts.dropFirst(10), starts.dropFirst(11)) {
            XCTAssertGreaterThanOrEqual(pair.1.timeIntervalSince(pair.0), 0.5 - 0.00001)
        }
        XCTAssertEqual(env.store.snapshot.verifiedWorks.count, 40)
    }

    func testRateLimitWithoutHeaderBacksOffAndThenCompletes() async throws {
        let env = try await environment(workCount: 1)
        defer { try? FileManager.default.removeItem(at: env.root) }
        let clock = TestClock()
        var calls = 0
        var progress: [String] = []
        let issues = await SubtitleWorkLookup.resolvePending(in: env.store, policy: policy(clock: clock),
            progress: { progress.append($0) }) { identifier in
                calls += 1
                if calls <= 2 { throw AsmrAPIError.rateLimited(retryAfter: nil) }
                return self.page(for: identifier)
            }
        XCTAssertTrue(issues.isEmpty)
        XCTAssertEqual(calls, 3)
        XCTAssertEqual(clock.sleeps, [5, 10])
        XCTAssertEqual(env.store.snapshot.groups.filter { $0.resolvedWork != nil }.count, 1)
        XCTAssertTrue(progress.contains { $0.contains("限流") })
        XCTAssertEqual(progress.last, "匹配进度 1/1")
    }

    func testRetryAfterPausesEveryWorkerAndRequestStartsRemainSpaced() async throws {
        let env = try await environment(workCount: 3)
        defer { try? FileManager.default.removeItem(at: env.root) }
        let clock = TestClock()
        let retryAfter = clock.now.addingTimeInterval(12)
        var starts: [Date] = []
        let issues = await SubtitleWorkLookup.resolvePending(in: env.store,
            policy: policy(clock: clock, interval: 1, concurrency: 3)) { identifier in
                starts.append(clock.now)
                if starts.count == 1 { throw AsmrAPIError.rateLimited(retryAfter: retryAfter) }
                return self.page(for: identifier)
            }
        XCTAssertTrue(issues.isEmpty)
        XCTAssertEqual(starts.count, 4)
        XCTAssertTrue(starts.dropFirst().allSatisfy { $0 >= retryAfter })
        for pair in zip(starts, starts.dropFirst()) {
            XCTAssertGreaterThanOrEqual(pair.1.timeIntervalSince(pair.0), 1)
        }
        XCTAssertEqual(env.store.snapshot.groups.filter { $0.resolvedWork != nil }.count, 3)
    }

    func testRateLimitExhaustionPausesBeforeDispatchingRemainingWorks() async throws {
        let env = try await environment(workCount: 2)
        defer { try? FileManager.default.removeItem(at: env.root) }
        let clock = TestClock()
        var requested: [String] = []
        let issues = await SubtitleWorkLookup.resolvePending(in: env.store, policy: policy(clock: clock)) { identifier in
            requested.append(identifier)
            throw AsmrAPIError.rateLimited(retryAfter: nil)
        }
        XCTAssertEqual(requested.count, 4)
        XCTAssertEqual(Set(requested).count, 1)
        XCTAssertEqual(clock.sleeps, [5, 10, 20])
        XCTAssertTrue(issues.contains { $0.contains("已重试 3 次") && $0.contains("继续匹配") })
        XCTAssertTrue(env.store.snapshot.groups.allSatisfy { $0.resolvedWork == nil })
        XCTAssertEqual(env.counter.writes, 1, "Failed lookups must not rewrite the imported index")
        let resumed = await SubtitleWorkLookup.resolvePending(in: env.store, policy: policy(clock: clock)) { identifier in
            self.page(for: identifier)
        }
        XCTAssertTrue(resumed.isEmpty)
        XCTAssertEqual(env.store.snapshot.verifiedWorks.count, 2)
    }

    func testCheckpointsBatchWritesAndAlreadyVerifiedWorksAreSkipped() async throws {
        let env = try await environment(workCount: 5)
        defer { try? FileManager.default.removeItem(at: env.root) }
        let issues = await SubtitleWorkLookup.resolvePending(in: env.store,
            policy: policy(checkpoint: 2)) { identifier in self.page(for: identifier) }
        XCTAssertTrue(issues.isEmpty)
        XCTAssertEqual(env.counter.writes, 4, "One import plus checkpoints of 2, 2 and 1 confirmed works")
        XCTAssertEqual(env.store.snapshot.verifiedWorks.count, 5)
        var repeatedRequests = 0
        _ = await SubtitleWorkLookup.resolvePending(in: env.store, policy: policy()) { identifier in
            repeatedRequests += 1
            return self.page(for: identifier)
        }
        XCTAssertEqual(repeatedRequests, 0)
        XCTAssertEqual(env.counter.writes, 4)
    }

    func testFatalNetworkErrorSavesPartialResultsAndCanResume() async throws {
        let env = try await environment(workCount: 5)
        defer { try? FileManager.default.removeItem(at: env.root) }
        var calls = 0
        let issues = await SubtitleWorkLookup.resolvePending(in: env.store, policy: policy()) { identifier in
            calls += 1
            if calls == 3 { throw AsmrAPIError.unauthorized }
            return self.page(for: identifier)
        }
        XCTAssertEqual(calls, 3)
        XCTAssertFalse(issues.isEmpty)
        XCTAssertEqual(env.store.snapshot.verifiedWorks.count, 2)
        XCTAssertEqual(env.counter.writes, 2)
        var remainingCalls = 0
        _ = await SubtitleWorkLookup.resolvePending(in: env.store, policy: policy()) { identifier in
            remainingCalls += 1
            return self.page(for: identifier)
        }
        XCTAssertEqual(remainingCalls, 3)
        XCTAssertEqual(env.store.snapshot.verifiedWorks.count, 5)
    }

    func testCancellationDuringCooldownStillSavesConfirmedPartialBatch() async throws {
        let env = try await environment(workCount: 4)
        defer { try? FileManager.default.removeItem(at: env.root) }
        let sleeper = PausedSleeper()
        var configured = policy()
        configured.sleep = { _ in await sleeper.wait(); try Task.checkCancellation() }
        var calls = 0
        let task = Task {
            await SubtitleWorkLookup.resolvePending(in: env.store, policy: configured) { identifier in
                calls += 1
                if calls == 2 { throw AsmrAPIError.rateLimited(retryAfter: nil) }
                return self.page(for: identifier)
            }
        }
        await sleeper.waitForEntry()
        task.cancel()
        sleeper.release()
        let issues = await task.value
        XCTAssertTrue(issues.isEmpty)
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(env.store.snapshot.verifiedWorks.count, 1)
        XCTAssertEqual(env.counter.writes, 2, "The final small batch must be saved outside the cancelled network task")
    }

    func testFatalFailureClosesTheSharedGateBeforeQueuedWorkersCanSearch() async throws {
        let env = try await environment(workCount: 4)
        defer { try? FileManager.default.removeItem(at: env.root) }
        var calls = 0
        let issues = await SubtitleWorkLookup.resolvePending(in: env.store, policy: policy(concurrency: 4)) { _ in
            calls += 1
            throw AsmrAPIError.unauthorized
        }
        XCTAssertEqual(calls, 1)
        XCTAssertFalse(issues.isEmpty)
        XCTAssertEqual(env.counter.writes, 1)
    }

    func testAmbiguousAndEmptyResultsRemainManualWhileUniqueExactMatchVerifies() async throws {
        let env = try await environment(workCount: 3)
        defer { try? FileManager.default.removeItem(at: env.root) }
        var calls = 0
        let issues = await SubtitleWorkLookup.resolvePending(in: env.store, policy: policy()) { identifier in
            calls += 1
            let exact = self.page(for: identifier).works[0]
            switch calls {
            case 1: return .init(works: [], hasNextPage: false)
            case 2: return .init(works: [exact, .init(catalogueID: "other", workID: exact.workID,
                                                   sourceID: identifier, title: "Other catalogue")], hasNextPage: false)
            default: return .init(works: [exact], hasNextPage: true)
            }
        }
        XCTAssertEqual(calls, 3)
        XCTAssertTrue(issues.contains { $0.contains("2 个作品尚待手动关联") })
        XCTAssertEqual(env.store.snapshot.verifiedWorks.count, 1,
                       "唯一精确 RJ 命中即为确认，翻页的模糊匹配不再一票否决")
        XCTAssertEqual(env.counter.writes, 2)
    }

    func testZeroIntervalMockStillBoundsConcurrentRequests() async throws {
        let env = try await environment(workCount: 9)
        defer { try? FileManager.default.removeItem(at: env.root) }
        var active = 0, peak = 0
        let issues = await SubtitleWorkLookup.resolvePending(in: env.store, policy: policy(concurrency: 4)) { identifier in
            active += 1
            peak = max(peak, active)
            defer { active -= 1 }
            try await Task.sleep(for: .milliseconds(1))
            return self.page(for: identifier)
        }
        XCTAssertTrue(issues.isEmpty)
        XCTAssertGreaterThan(peak, 1)
        XCTAssertLessThanOrEqual(peak, 4)
        XCTAssertEqual(env.store.snapshot.verifiedWorks.count, 9)
    }

    // MARK: - 多 lane 与负缓存

    @MainActor private final class EndpointRecorder {
        var used: Set<String> = []
        var attempts: [String: Int] = [:]
    }

    private func syntheticWork(_ digits: Int) throws -> Work {
        try Work(id: digits, title: "Synthetic \(digits)",
                 sourceId: "RJ" + String(format: "%08d", digits), duration: 300, sourceMount: nil)
    }

    func testMultiLanesServeLookupsAcrossEndpointsWithoutCrossTalk() async throws {
        let env = try await environment(workCount: 4)
        defer { try? FileManager.default.removeItem(at: env.root) }
        let recorder = EndpointRecorder()
        let official = EndpointID.official.endpoint
        let mirror = EndpointID.mirror100.endpoint
        let issues = await SubtitleWorkLookup.resolvePending(in: env.store, policy: policy(concurrency: 4),
            channels: SubtitleWorkLookup.Channels(
                direct: nil,
                search: { identifier, endpoint in
                    recorder.used.insert(EndpointID.id(for: endpoint)?.rawValue ?? endpoint.baseURL.host ?? "?")
                    return self.page(for: identifier)
                },
                authoritativeEndpoint: nil),
            endpoints: [official, mirror])
        XCTAssertTrue(issues.isEmpty)
        XCTAssertEqual(recorder.used, ["official", "mirror-100"], "两条 lane 都参与发号")
        XCTAssertEqual(env.store.snapshot.verifiedWorks.count, 4)
    }

    func testAuthoritativeMissMarksNegativeCacheAndResumeSkipsMarkedGroups() async throws {
        let env = try await environment(workCount: 2)
        defer { try? FileManager.default.removeItem(at: env.root) }
        let official = EndpointID.official.endpoint
        let mirror = EndpointID.mirror100.endpoint
        let issues = await SubtitleWorkLookup.resolvePending(in: env.store, policy: policy(),
            channels: SubtitleWorkLookup.Channels(
                direct: { _, _ in .notFound },
                search: { _, _ in .init(works: [], hasNextPage: false) },
                authoritativeEndpoint: official),
            endpoints: [mirror, official])
        let expectedMissIssue = String(
            format: NeiroLocalization.string("%lld 个作品未在目录中找到，已跳过，可重试或手动关联。"),
            2
        )
        XCTAssertTrue(issues.contains(expectedMissIssue))
        XCTAssertTrue(env.store.snapshot.groups.allSatisfy(\.lookupMissed))
        XCTAssertEqual(env.counter.writes, 2, "一次导入 + 一次负缓存标记提交")

        var resumedRequests = 0
        let resumed = await SubtitleWorkLookup.resolvePending(in: env.store, policy: policy(),
            channels: SubtitleWorkLookup.Channels(
                direct: { _, _ in .notFound },
                search: { _, _ in resumedRequests += 1; return .init(works: [], hasNextPage: false) },
                authoritativeEndpoint: official),
            endpoints: [official])
        XCTAssertTrue(resumed.isEmpty)
        XCTAssertEqual(resumedRequests, 0, "已确认未收录的 RJ 不再重复查询")

        try await env.store.resetLookupMisses()
        XCTAssertTrue(env.store.snapshot.groups.allSatisfy { !$0.lookupMissed })
    }

    func testMirrorMissIsReverifiedOnAuthoritativeEndpointBeforeCaching() async throws {
        let env = try await environment(workCount: 1, firstWorkID: 101)
        defer { try? FileManager.default.removeItem(at: env.root) }
        let recorder = EndpointRecorder()
        let official = EndpointID.official.endpoint
        let mirror = EndpointID.mirror100.endpoint
        let issues = await SubtitleWorkLookup.resolvePending(in: env.store, policy: policy(),
            channels: SubtitleWorkLookup.Channels(
                direct: { digits, endpoint in
                    recorder.attempts[EndpointID.id(for: endpoint)?.rawValue ?? "?", default: 0] += 1
                    return endpoint == mirror ? .notFound : .found(try self.syntheticWork(digits))
                },
                search: { _, _ in .init(works: [], hasNextPage: false) },
                authoritativeEndpoint: official),
            endpoints: [mirror])
        XCTAssertTrue(issues.isEmpty)
        XCTAssertEqual(recorder.attempts["mirror-100"], 1)
        XCTAssertEqual(recorder.attempts["official"], 1, "镜像未收录后必须到权威端点复核")
        XCTAssertEqual(env.store.snapshot.verifiedWorks.count, 1)
        XCTAssertFalse(env.store.snapshot.groups.allSatisfy(\.lookupMissed))
    }

    func testLaneFailureRetriesThenReassignsIdentifierToHealthyLane() async throws {
        let env = try await environment(workCount: 2)
        defer { try? FileManager.default.removeItem(at: env.root) }
        let recorder = EndpointRecorder()
        let official = EndpointID.official.endpoint
        let mirror = EndpointID.mirror100.endpoint
        let issues = await SubtitleWorkLookup.resolvePending(in: env.store, policy: policy(clock: TestClock(), concurrency: 2),
            channels: SubtitleWorkLookup.Channels(
                direct: { digits, endpoint in
                    let key = EndpointID.id(for: endpoint)?.rawValue ?? "?"
                    recorder.attempts[key, default: 0] += 1
                    if endpoint == mirror { throw AsmrAPIError.transport(URLError(.timedOut)) }
                    return .found(try self.syntheticWork(digits))
                },
                search: { _, _ in .init(works: [], hasNextPage: false) },
                authoritativeEndpoint: official),
            endpoints: [mirror, official])
        XCTAssertTrue(issues.isEmpty)
        XCTAssertEqual(env.store.snapshot.verifiedWorks.count, 2)
        XCTAssertGreaterThanOrEqual(recorder.attempts["mirror-100"] ?? 0, 2, "熔断前先做瞬态重试")
        XCTAssertGreaterThanOrEqual(recorder.attempts["official"] ?? 0, 2, "熔断后任务交还健康 lane")
    }

    func testSourceIDMismatchFallsBackToSearchAndFallsBackToManualWhenEmpty() async throws {
        let env = try await environment(workCount: 1, firstWorkID: 101)
        defer { try? FileManager.default.removeItem(at: env.root) }
        let official = EndpointID.official.endpoint
        var searchRequests = 0
        let issues = await SubtitleWorkLookup.resolvePending(in: env.store, policy: policy(),
            channels: SubtitleWorkLookup.Channels(
                direct: { _, _ in .found(try Work(id: 99999999, title: "Mismatched",
                                                  sourceId: "RJ09999999", duration: 300, sourceMount: nil)) },
                search: { _, _ in searchRequests += 1; return .init(works: [], hasNextPage: false) },
                authoritativeEndpoint: official),
            endpoints: [official])
        XCTAssertEqual(searchRequests, 1, "直查番号不一致时先走 RJ 搜索兜底，仍未找到才转手动或未收录")
        XCTAssertFalse(issues.isEmpty)
        XCTAssertEqual(env.store.snapshot.verifiedWorks.count, 0)
        XCTAssertEqual(env.store.snapshot.groups.first?.resolvedWork?.workID, nil)
    }

    func testSourceIDMismatchVerifiesWhenFallbackSearchFindsExactRJ() async throws {
        let env = try await environment(workCount: 1, firstWorkID: 910001)
        defer { try? FileManager.default.removeItem(at: env.root) }
        let official = EndpointID.official.endpoint
        var searchRequests = 0
        let issues = await SubtitleWorkLookup.resolvePending(in: env.store, policy: policy(),
            channels: SubtitleWorkLookup.Channels(
                direct: { _, _ in .found(try Work(id: 99999999, title: "Mismatched",
                                                  sourceId: "RJ09999999", duration: 300, sourceMount: nil)) },
                search: { identifier, _ in searchRequests += 1; return self.page(for: identifier) },
                authoritativeEndpoint: official),
            endpoints: [official])
        XCTAssertEqual(searchRequests, 1)
        XCTAssertTrue(issues.isEmpty)
        XCTAssertEqual(env.store.snapshot.verifiedWorks.count, 1)
        XCTAssertEqual(env.store.snapshot.groups.first?.resolvedWork?.sourceID, "RJ00910001")
    }

    func testMirrorVerificationHonorsRetryAfterAndRetriesSameWork() async throws {
        let env = try await environment(workCount: 1)
        defer { try? FileManager.default.removeItem(at: env.root) }
        let clock = TestClock()
        let initial = clock.now
        let official = EndpointID.official.endpoint
        let mirror = EndpointID.mirror100.endpoint
        var attempts = 0
        let issues = await SubtitleWorkLookup.resolvePending(in: env.store, policy: policy(clock: clock),
            channels: .init(direct: { digits, endpoint in
                if endpoint == mirror { return .notFound }
                attempts += 1
                if attempts == 1 { throw AsmrAPIError.rateLimited(retryAfter: initial.addingTimeInterval(20)) }
                XCTAssertGreaterThanOrEqual(clock.now.timeIntervalSince(initial), 20)
                return .found(try self.syntheticWork(digits))
            }, search: { _, _ in .init(works: [], hasNextPage: false) }, authoritativeEndpoint: official),
            endpoints: [mirror])
        XCTAssertTrue(issues.isEmpty)
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(env.store.snapshot.verifiedWorks.count, 1)
    }

    func testVerificationSavesEachConfiguredCheckpoint() async throws {
        let env = try await environment(workCount: 3)
        defer { try? FileManager.default.removeItem(at: env.root) }
        let official = EndpointID.official.endpoint
        let mirror = EndpointID.mirror100.endpoint
        let issues = await SubtitleWorkLookup.resolvePending(in: env.store, policy: policy(checkpoint: 1),
            channels: .init(direct: { digits, endpoint in
                endpoint == mirror ? .notFound : .found(try self.syntheticWork(digits))
            }, search: { _, _ in .init(works: [], hasNextPage: false) }, authoritativeEndpoint: official),
            endpoints: [mirror])
        XCTAssertTrue(issues.isEmpty)
        XCTAssertEqual(env.store.snapshot.verifiedWorks.count, 3)
        XCTAssertEqual(env.counter.writes, 4, "一次导入加三个复核检查点")
    }

    func testFailedAuthorityDoesNotStartAnUnthrottledVerificationWave() async throws {
        let env = try await environment(workCount: 2)
        defer { try? FileManager.default.removeItem(at: env.root) }
        let official = EndpointID.official.endpoint
        let mirror = EndpointID.mirror100.endpoint
        var authoritativeRequests = 0
        let issues = await SubtitleWorkLookup.resolvePending(in: env.store, policy: policy(clock: TestClock()),
            channels: .init(direct: { _, endpoint in
                if endpoint == official {
                    authoritativeRequests += 1
                    throw AsmrAPIError.transport(URLError(.timedOut))
                }
                return .notFound
            }, search: { _, _ in .init(works: [], hasNextPage: false) }, authoritativeEndpoint: official),
            endpoints: [official, mirror])
        XCTAssertEqual(authoritativeRequests, 3, "主阶段重试耗尽后，复核不能绕过熔断重新发请求")
        XCTAssertFalse(issues.isEmpty)
        XCTAssertTrue(env.store.snapshot.groups.allSatisfy { !$0.lookupMissed && $0.resolvedWork == nil })
    }

    func testLocalWorksPreMatchResolvesWithoutNetworkRequests() async throws {
        let env = try await environment(workCount: 1, firstWorkID: 60049)
        defer { try? FileManager.default.removeItem(at: env.root) }
        let token = UUID().uuidString
        defer { APIClientRoutingMockURLProtocol.clear(token: token) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [APIClientRoutingMockURLProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Test-Token": token]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let host = "subtitle-local-prematch.test"
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 500), forHost: host, token: token)
        let api = AsmrAPI(client: APIClient(baseURL: try XCTUnwrap(URL(string: "https://\(host)")),
                                          session: session))
        let localWorks = [SubtitleWorkReference(workID: 60049, sourceID: "RJ060049", title: "Local Cached Work")]

        let issues = await SubtitleWorkLookup.resolvePending(in: env.store, api: api, policy: policy(), localWorks: localWorks)

        XCTAssertTrue(issues.isEmpty)
        XCTAssertTrue(APIClientRoutingMockURLProtocol.requestLog(token: token).isEmpty,
                      "本地已缓存元数据命中后不应发起远端 HTTP 请求")
        let group = try XCTUnwrap(env.store.snapshot.groups.first)
        XCTAssertEqual(group.resolvedWork?.workID, 60049)
        XCTAssertEqual(group.resolvedWork?.title, "Local Cached Work")
    }

    func testMultiLaneGlobalPacerHonorsInitialRequestInterval() async throws {
        let env = try await environment(workCount: 3, firstWorkID: 101)
        defer { try? FileManager.default.removeItem(at: env.root) }
        let clock = TestClock()
        var customPolicy = policy(clock: clock, interval: 0.05, concurrency: 2)
        customPolicy.initialRequestInterval = 0.25
        let official = EndpointID.official.endpoint
        let mirror = EndpointID.mirror100.endpoint

        let issues = await SubtitleWorkLookup.resolvePending(in: env.store, policy: customPolicy,
            channels: .init(direct: { digits, _ in .found(try self.syntheticWork(digits)) },
                            search: { _, _ in .init(works: [], hasNextPage: false) },
                            authoritativeEndpoint: official),
            endpoints: [official, mirror])

        XCTAssertTrue(issues.isEmpty)
        XCTAssertEqual(env.store.snapshot.verifiedWorks.count, 3)
        XCTAssertTrue(clock.sleeps.contains { $0 >= 0.25 && $0 < 0.5 },
                      "GlobalPacer 应尊重配置的 initialRequestInterval，而不是写死 1.0 秒退化节奏")
    }

    private func policy(clock: TestClock? = nil, interval: TimeInterval = 0, concurrency: Int = 1,
                        checkpoint: Int = 100) -> SubtitleWorkLookup.Policy {
        var policy = SubtitleWorkLookup.Policy(minimumRequestInterval: interval,
            maximumConcurrentRequests: concurrency, checkpointSize: checkpoint)
        if let clock {
            policy.now = { clock.now }
            policy.sleep = { seconds in try await clock.sleep(seconds) }
        }
        return policy
    }

    private func page(for identifier: String) -> SubtitleWorkLookup.SearchPage {
        .init(works: [.init(workID: Int(identifier.dropFirst(2))!, sourceID: identifier,
                           title: "Synthetic \(identifier)")], hasNextPage: false)
    }

    private struct Environment {
        let root: URL
        let store: SubtitleLibraryStore
        let counter: WriteCounter
    }

    private func environment(workCount: Int, firstWorkID: Int = 101) async throws -> Environment {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("NeiroLookup-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let archive = root.appendingPathComponent("collection.zip")
        try Data("Synthetic archive".utf8).write(to: archive)
        let importer = SubtitleImportService { _, destination, _, _ in
            var entries: [SubtitleArchiveEntry] = []
            for index in 0..<workCount {
                let path = String(format: "RJ%08d/01.lrc", index + firstWorkID)
                let url = destination.appendingPathComponent(path)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                let data = Data("[00:01.00]Synthetic work \(index)".utf8)
                try data.write(to: url)
                entries.append(.init(relativePath: path, fileURL: url, byteCount: Int64(data.count)))
            }
            return SubtitleArchiveExtraction(entries: entries, diagnostics: [])
        }
        let counter = WriteCounter()
        let store = SubtitleLibraryStore(directory: root.appendingPathComponent("Library"), importService: importer,
            writeIndex: { data, url in counter.writes += 1; try data.write(to: url, options: .atomic) })
        _ = try await store.importArchive(url: archive)
        return Environment(root: root, store: store, counter: counter)
    }

    @MainActor private final class WriteCounter { var writes = 0 }

    @MainActor private final class TestClock {
        var now = Date(timeIntervalSince1970: 1_700_000_000)
        var sleeps: [TimeInterval] = []

        func sleep(_ seconds: TimeInterval) async throws {
            try Task.checkCancellation()
            sleeps.append(seconds)
            now = now.addingTimeInterval(seconds)
            await Task.yield()
            try Task.checkCancellation()
        }
    }

    @MainActor private final class PausedSleeper {
        private var entered = false
        private var enteredWaiter: CheckedContinuation<Void, Never>?
        private var releaseWaiter: CheckedContinuation<Void, Never>?

        func wait() async {
            entered = true
            enteredWaiter?.resume()
            enteredWaiter = nil
            await withCheckedContinuation { releaseWaiter = $0 }
        }

        func waitForEntry() async {
            if !entered { await withCheckedContinuation { enteredWaiter = $0 } }
        }

        func release() { releaseWaiter?.resume(); releaseWaiter = nil }
    }
}

private final class SubtitleLookupPathMockURLProtocol: URLProtocol {
    private struct Entry {
        let statusCode: Int
        let body: Data
    }

    private final class Bucket {
        var responsesByPath: [String: Entry] = [:]
        var recordedPaths: [String] = []
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var buckets: [String: Bucket] = [:]

    static func setResponse(statusCode: Int, body: Data, path: String, token: String) {
        lock.lock()
        defer { lock.unlock() }
        let bucket = buckets[token] ?? Bucket()
        bucket.responsesByPath[path] = Entry(statusCode: statusCode, body: body)
        buckets[token] = bucket
    }

    static func paths(token: String) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return buckets[token]?.recordedPaths ?? []
    }

    static func clear(token: String) {
        lock.lock()
        defer { lock.unlock() }
        buckets[token] = nil
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let token = request.value(forHTTPHeaderField: "X-Test-Token") ?? ""
        let path = url.path
        Self.lock.lock()
        let bucket = Self.buckets[token] ?? Bucket()
        bucket.recordedPaths.append(path)
        let entry = bucket.responsesByPath[path] ?? Entry(statusCode: 404, body: Data())
        Self.buckets[token] = bucket
        Self.lock.unlock()

        if let response = HTTPURLResponse(
            url: url,
            statusCode: entry.statusCode,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        ) {
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        }
        client?.urlProtocol(self, didLoad: entry.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
