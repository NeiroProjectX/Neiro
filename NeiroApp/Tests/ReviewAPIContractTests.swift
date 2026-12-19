import Foundation
import XCTest
@testable import Neiro

/// 验证进度更新请求的查询参数与 JSON 字段。
final class ReviewAPIContractTests: XCTestCase {
    @MainActor
    func testClearProgressUsesProgressOnlyAndExplicitNull() async throws {
        let (api, host, session) = makeAPI()
        defer { session.invalidateAndCancel(); ReviewContractURLProtocol.remove(host: host) }
        try await api.updateReviewProgress(workId: 42, progress: nil)
        let request = try XCTUnwrap(ReviewContractURLProtocol.request(host: host))
        XCTAssertEqual(request.httpMethod, "PUT")
        XCTAssertEqual(request.url?.path, "/api/review")
        XCTAssertEqual(query(request)["starOnly"], "false")
        XCTAssertEqual(query(request)["progressOnly"], "true")
        let body = try body(request)
        XCTAssertEqual(body["work_id"] as? Int, 42)
        XCTAssertTrue(body["progress"] is NSNull)
        XCTAssertEqual(Set(body.keys), Set(["work_id", "progress"]), "进度更新不能触碰评分或评语")
    }

    @MainActor
    func testSettingProgressUsesSamePartialUpdateContract() async throws {
        let (api, host, session) = makeAPI()
        defer { session.invalidateAndCancel(); ReviewContractURLProtocol.remove(host: host) }
        try await api.updateReviewProgress(workId: 42, progress: "listened")
        let request = try XCTUnwrap(ReviewContractURLProtocol.request(host: host))
        XCTAssertEqual(query(request)["starOnly"], "false")
        XCTAssertEqual(query(request)["progressOnly"], "true")
        XCTAssertEqual(try body(request)["progress"] as? String, "listened")
    }

    @MainActor
    func testFullReviewClearsFieldsExplicitly() async throws {
        let (api, host, session) = makeAPI()
        defer { session.invalidateAndCancel(); ReviewContractURLProtocol.remove(host: host) }
        try await api.updateReviewFull(workId: 42, rating: nil, reviewText: nil, progress: nil)
        let request = try XCTUnwrap(ReviewContractURLProtocol.request(host: host))
        XCTAssertEqual(query(request)["starOnly"], "false")
        XCTAssertNil(query(request)["progressOnly"])
        let body = try body(request)
        for key in ["rating", "review_text", "progress"] { XCTAssertTrue(body[key] is NSNull, key) }
    }

    @MainActor
    func testReviewSortingAndPaginationReachServer() async throws {
        let (api, host, session) = makeAPI()
        defer { session.invalidateAndCancel(); ReviewContractURLProtocol.remove(host: host) }
        _ = try await api.getUserReviews(filter: "marked", page: 3, pageSize: 40, order: .userRating, sort: .asc)
        let request = try XCTUnwrap(ReviewContractURLProtocol.request(host: host))
        XCTAssertEqual(query(request), ["filter": "marked", "page": "3", "pageSize": "40", "order": "userRating", "sort": "asc"])
        _ = try await api.getUserReviews()
        let defaults = query(try XCTUnwrap(ReviewContractURLProtocol.request(host: host)))
        XCTAssertEqual(defaults["order"], "updated_at")
        XCTAssertEqual(defaults["sort"], "desc")
    }

    func testReviewMenuOrderAndAgePriority() {
        XCTAssertEqual(ReviewOrder.allCases.map(\.label),
                       ["R18", "全年龄", "标记时间", "发布时间", "评论数量", "售出数量", "我的评价"])
        XCTAssertEqual(ReviewOrder.r18.apiValue, "nsfw")
        XCTAssertEqual(ReviewOrder.allAges.apiValue, "nsfw")
        XCTAssertEqual(ReviewOrder.r18.sortOnSelection(from: .asc), .desc)
        XCTAssertEqual(ReviewOrder.allAges.sortOnSelection(from: .desc), .asc)
    }

    @MainActor
    func testBatchPreservesFailedSelectionAndReviewFields() async throws {
        let (api, host, session) = makeAPI()
        defer { session.invalidateAndCancel(); ReviewContractURLProtocol.remove(host: host) }
        let auth = AuthSession(api: ReviewBatchAuthAPI(client: api.client), keychain: ReviewBatchKeychain())
        await auth.login(name: "owner", password: "test")
        let service = UserReviewService(api: api, auth: auth)
        await service.ensureSynced()
        ReviewContractURLProtocol.respond(host: host, responses: [
            (200, #"{"works":[{"id":1,"title":"one","progress":"marked","userRating":4,"review_text":"keep"},{"id":2,"title":"two","progress":"marked","userRating":5,"review_text":"also keep"}],"pagination":{"currentPage":1,"pageSize":20,"totalCount":2}}"#),
            (200, #"{"message":"ok"}"#), (500, #"{"error":"failed"}"#)
        ])
        await service.loadMyProgress(filter: .marked, page: 1, pageSize: 20)
        var selected = ProgressManagementSelection()
        selected.selectPage(service.myWorks)
        let result = await service.updateProgressBatch(works: selected.selectedWorks, to: nil,
                                                       expectedSessionKey: try XCTUnwrap(auth.authenticatedSessionKey))
        selected.remove(result.succeeded)
        XCTAssertEqual(result.succeeded, [1])
        XCTAssertEqual(Set(result.failures.keys), [2])
        XCTAssertEqual(selected.ids, [2])
        XCTAssertNil(service.snapshot(for: 1)?.progress)
        XCTAssertEqual(service.snapshot(for: 1)?.rating, 4)
        XCTAssertEqual(service.snapshot(for: 1)?.reviewText, "keep")
        XCTAssertEqual(service.snapshot(for: 2)?.progress, .marked)
        XCTAssertEqual(service.snapshot(for: 2)?.rating, 5)
        XCTAssertFalse(service.isBatchUpdating)
    }

    @MainActor
    func testSelectAllReadsEveryPageWithoutReplacingVisibleList() async throws {
        let (api, host, session) = makeAPI()
        defer { session.invalidateAndCancel(); ReviewContractURLProtocol.remove(host: host) }
        let auth = AuthSession(api: ReviewBatchAuthAPI(client: api.client), keychain: ReviewBatchKeychain())
        await auth.login(name: "owner", password: "test")
        let service = UserReviewService(api: api, auth: auth)
        ReviewContractURLProtocol.respond(host: host, responses: [
            (200, #"{"works":[{"id":1,"title":"one","progress":"marked"}],"pagination":{"currentPage":1,"pageSize":1,"totalCount":2}}"#),
            (200, #"{"works":[{"id":2,"title":"two","progress":"marked"}],"pagination":{"currentPage":2,"pageSize":1,"totalCount":2}}"#)
        ])
        let works = try await service.loadProgressSelection(filter: .marked, order: .markedAt, sort: .desc,
                                                            expectedSessionKey: XCTUnwrap(auth.authenticatedSessionKey))
        XCTAssertEqual(works.map(\.id), [1, 2])
        XCTAssertTrue(service.myWorks.isEmpty)
        XCTAssertEqual(service.myListState, .idle)
        XCTAssertEqual(service.snapshot(for: 2)?.completeness, .complete)
        XCTAssertEqual(query(try XCTUnwrap(ReviewContractURLProtocol.request(host: host)))["page"], "2")
    }

    @MainActor
    func testOldAccountBatchCannotWriteUsingNewAccount() async throws {
        let (api, host, session) = makeAPI()
        defer { session.invalidateAndCancel(); ReviewContractURLProtocol.remove(host: host) }
        let auth = AuthSession(api: ReviewBatchAuthAPI(client: api.client), keychain: ReviewBatchKeychain())
        await auth.login(name: "owner", password: "test")
        let oldKey = try XCTUnwrap(auth.authenticatedSessionKey)
        let service = UserReviewService(api: api, auth: auth)
        await service.ensureSynced()
        await auth.login(name: "other", password: "test")
        let work = try JSONDecoder().decode(Work.self, from: Data(#"{"id":1,"title":"one"}"#.utf8))
        let result = await service.updateProgressBatch(works: [work], to: .listened, expectedSessionKey: oldKey)
        XCTAssertTrue(result.succeeded.isEmpty)
        XCTAssertNotNil(result.failures[1])
        XCTAssertNil(ReviewContractURLProtocol.request(host: host))
    }

    @MainActor
    func testEnsureCompleteReviewReusesExhaustedSessionIndexAndRefreshesOnForce() async throws {
        let (api, host, session) = makeAPI()
        defer { session.invalidateAndCancel(); ReviewContractURLProtocol.remove(host: host) }
        let auth = AuthSession(api: ReviewBatchAuthAPI(client: api.client), keychain: ReviewBatchKeychain())
        await auth.login(name: "owner", password: "test")
        let service = UserReviewService(api: api, auth: auth)
        await service.ensureSynced()

        ReviewContractURLProtocol.respond(host: host, responses: [
            (200, #"{"works":[{"id":1,"title":"marked","progress":"marked","userRating":5,"review_text":"keep"}],"pagination":{"currentPage":1,"pageSize":100,"totalCount":101}}"#),
            (200, #"{"works":[{"id":2,"title":"listened","progress":"listened"}],"pagination":{"currentPage":2,"pageSize":100,"totalCount":101}}"#),
            (200, #"{"works":[{"id":1,"title":"marked","progress":"marked","userRating":5,"review_text":"keep"},{"id":99,"title":"remote","progress":"listening"}],"pagination":{"currentPage":1,"pageSize":100,"totalCount":2}}"#)
        ])

        await service.ensureCompleteReview(for: 50)
        XCTAssertEqual(service.snapshot(for: 50)?.completeness, .complete)
        XCTAssertNil(service.snapshot(for: 50)?.progress)
        XCTAssertEqual(service.snapshot(for: 1)?.reviewText, "keep")
        XCTAssertEqual(service.snapshot(for: 2)?.progress, .listened)
        XCTAssertEqual(ReviewContractURLProtocol.requestCount(host: host), 2)

        // 同一会话内再次进入其他未标记作品时直接命中已耗尽的全量索引，不重复请求 `/api/review`。
        await service.ensureCompleteReview(for: 99)
        XCTAssertEqual(service.snapshot(for: 99)?.completeness, .complete)
        XCTAssertNil(service.snapshot(for: 99)?.progress)
        XCTAssertEqual(ReviewContractURLProtocol.requestCount(host: host), 2)

        // 显式强制刷新时绕过索引缓存，回源拉取远端新增标记。
        await service.ensureCompleteReview(for: 99, forceRefresh: true)
        XCTAssertEqual(service.snapshot(for: 99)?.progress, .listening)
        XCTAssertEqual(ReviewContractURLProtocol.requestCount(host: host), 3)
    }

    @MainActor
    func testProgressWriteDoesNotTriggerReviewWritingState() async throws {
        let (api, host, session) = makeAPI()
        defer { session.invalidateAndCancel(); ReviewContractURLProtocol.remove(host: host) }
        let auth = AuthSession(api: ReviewBatchAuthAPI(client: api.client), keychain: ReviewBatchKeychain())
        await auth.login(name: "owner", password: "test")
        let service = UserReviewService(api: api, auth: auth)
        await service.ensureSynced()

        ReviewContractURLProtocol.respond(host: host, responses: [
            (200, #"{"works":[],"pagination":{"currentPage":1,"pageSize":100,"totalCount":0}}"#),
            (200, #"{"message":"updated"}"#),
            (200, #"{"message":"saved"}"#)
        ])
        await service.ensureCompleteReview(for: 1)

        let work = try JSONDecoder().decode(Work.self, from: Data(#"{"id":1,"title":"one"}"#.utf8))
        ReviewContractURLProtocol.hold(host: host)
        let progressTask = Task {
            await service.updateProgress(work: work, to: .listening)
        }
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertTrue(service.progressWritingWorks.contains(1))
        XCTAssertTrue(service.reviewWritingWorks.isEmpty, "更新作品进度时不得触发评价区写入骨架态")
        XCTAssertTrue(service.writingWorks.contains(1))

        ReviewContractURLProtocol.release(host: host)
        let updated = await progressTask.value
        XCTAssertTrue(updated)
        XCTAssertTrue(service.progressWritingWorks.isEmpty)
        XCTAssertTrue(service.writingWorks.isEmpty)

        ReviewContractURLProtocol.hold(host: host)
        let reviewTask = Task {
            await service.saveReview(workID: 1, rating: 5, reviewText: "nice", progress: .listening)
        }
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertTrue(service.reviewWritingWorks.contains(1))
        XCTAssertTrue(service.progressWritingWorks.isEmpty, "仅更新评分与评论时状态按钮不应变成更新中")
        XCTAssertTrue(service.writingWorks.contains(1))

        ReviewContractURLProtocol.release(host: host)
        let saved = await reviewTask.value
        XCTAssertTrue(saved)
        XCTAssertTrue(service.reviewWritingWorks.isEmpty)
    }

    func testPageSelectionAccumulatesAndDeduplicates() throws {
        let one = try JSONDecoder().decode(Work.self, from: Data(#"{"id":1,"title":"one"}"#.utf8))
        let two = try JSONDecoder().decode(Work.self, from: Data(#"{"id":2,"title":"two"}"#.utf8))
        var selected = ProgressManagementSelection()
        selected.selectPage([one])
        selected.selectPage([one, two])
        XCTAssertEqual(selected.ids, [1, 2])
        selected.toggle(one)
        XCTAssertEqual(selected.ids, [2])
        selected.clear()
        XCTAssertEqual(selected.count, 0)
    }

    @MainActor
    func testLoadMyProgressPrefillsCachedFilterAcrossEmptySwitch() async throws {
        let (api, host, session) = makeAPI()
        defer {
            ReviewContractURLProtocol.release(host: host)
            session.invalidateAndCancel()
            ReviewContractURLProtocol.remove(host: host)
        }
        let auth = AuthSession(api: ReviewBatchAuthAPI(client: api.client), keychain: ReviewBatchKeychain())
        await auth.login(name: "owner", password: "test")
        let service = UserReviewService(api: api, auth: auth)
        await service.ensureSynced()

        ReviewContractURLProtocol.respond(host: host, responses: [
            (200, #"{"works":[{"id":77,"title":"marked-work","progress":"marked"}],"pagination":{"currentPage":1,"pageSize":20,"totalCount":1}}"#),
            (200, #"{"works":[],"pagination":{"currentPage":1,"pageSize":20,"totalCount":0}}"#),
            (200, #"{"works":[{"id":77,"title":"marked-work","progress":"marked"}],"pagination":{"currentPage":1,"pageSize":20,"totalCount":1}}"#)
        ])

        await service.loadMyProgress(filter: .marked, page: 1, pageSize: 20)
        XCTAssertEqual(service.myWorks.map(\.id), [77])

        await service.loadMyProgress(filter: .listening, page: 1, pageSize: 20)
        XCTAssertTrue(service.myWorks.isEmpty)

        // 请求仍在途时应同步回填对应筛选的缓存列表，不以空数组触发骨架屏。
        ReviewContractURLProtocol.hold(host: host)
        let reloadTask = Task { await service.loadMyProgress(filter: .marked, page: 1, pageSize: 20) }
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(service.myListState, .loading)
        XCTAssertEqual(service.myWorks.map(\.id), [77])

        ReviewContractURLProtocol.release(host: host)
        await reloadTask.value
        XCTAssertEqual(service.myListState, .loaded)
        XCTAssertEqual(service.myWorks.map(\.id), [77])
    }

    @MainActor
    private func makeAPI() -> (AsmrAPI, String, URLSession) {
        let host = "review-\(UUID().uuidString.lowercased()).invalid"
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ReviewContractURLProtocol.self]
        let session = URLSession(configuration: configuration)
        let client = APIClient(baseURL: URL(string: "https://\(host)")!, session: session)
        client.configureAuth(tokenProvider: { "test-only" }, onUnauthorized: {})
        return (AsmrAPI(client: client), host, session)
    }

    private func query(_ request: URLRequest) -> [String: String] {
        let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
    }

    private func body(_ request: URLRequest) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
    }
}

private final class ReviewContractURLProtocol: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var requests: [String: URLRequest] = [:]
    nonisolated(unsafe) private static var counts: [String: Int] = [:]
    nonisolated(unsafe) private static var responses: [String: [(Int, String)]] = [:]
    nonisolated(unsafe) private static var holds: [String: DispatchSemaphore] = [:]
    static func respond(host: String, responses values: [(Int, String)]) {
        lock.lock(); defer { lock.unlock() }
        responses[host] = values
    }
    static func hold(host: String) {
        lock.lock(); defer { lock.unlock() }
        holds[host] = DispatchSemaphore(value: 0)
    }
    static func release(host: String) {
        lock.lock()
        let sem = holds.removeValue(forKey: host)
        lock.unlock()
        sem?.signal()
    }

    static func request(host: String) -> URLRequest? {
        lock.lock(); defer { lock.unlock() }
        return requests[host]
    }
    static func requestCount(host: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        return counts[host] ?? 0
    }
    static func remove(host: String) {
        lock.lock(); defer { lock.unlock() }
        requests.removeValue(forKey: host)
        counts.removeValue(forKey: host)
        responses.removeValue(forKey: host)
        holds.removeValue(forKey: host)?.signal()
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var captured = request
        if captured.httpBody == nil, let stream = captured.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 1024)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count < 0 {
                    client?.urlProtocol(self, didFailWithError: stream.streamError ?? URLError(.cannotDecodeRawData))
                    return
                }
                if count == 0 { break }
                data.append(contentsOf: buffer.prefix(count))
            }
            captured.httpBody = data
        }
        Self.lock.lock()
        let host = request.url!.host!
        Self.requests[host] = captured
        Self.counts[host, default: 0] += 1
        let configured = Self.responses[host]?.isEmpty == false ? Self.responses[host]?.removeFirst() : nil
        let holdSemaphore = Self.holds[host]
        Self.lock.unlock()
        holdSemaphore?.wait()
        let response = HTTPURLResponse(url: request.url!, statusCode: configured?.0 ?? 200, httpVersion: nil, headerFields: nil)!
        let defaultJSON = request.httpMethod == "GET"
            ? #"{"works":[],"pagination":{"currentPage":1,"pageSize":20,"totalCount":0}}"#
            : #"{"message":"ok"}"#
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data((configured?.1 ?? defaultJSON).utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@MainActor
private final class ReviewBatchAuthAPI: AuthSessionAPI {
    let client: APIClient
    init(client: APIClient) { self.client = client }
    func loginWithEndpoint(name: String, password: String) async throws -> EndpointBoundResponse<LoginResponse> {
        let data = try JSONSerialization.data(withJSONObject: ["token": "test-token", "user": ["name": name, "loggedIn": true]])
        let response = try JSONDecoder().decode(LoginResponse.self, from: data)
        return EndpointBoundResponse(value: response, endpoint: EndpointID.official.endpoint)
    }
    func getCurrentUserWithEndpoint() async throws -> EndpointBoundResponse<AuthMeResponse> { throw URLError(.unsupportedURL) }
}

private final class ReviewBatchKeychain: AuthKeychain {
    private var token: String?
    func saveToken(_ token: String) throws { self.token = token }
    func readToken() throws -> String { guard let token else { throw URLError(.userAuthenticationRequired) }; return token }
    func deleteToken() throws { token = nil }
}
