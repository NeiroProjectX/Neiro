import Foundation
import XCTest
@testable import Neiro

@MainActor
final class RecommendationServiceTests: XCTestCase {
    func testPendingRestoreAndLoginWaitWithoutRequestsThenLoadBeforeLifecycleSync() async throws {
        for restoring in [true, false] {
            let started = expectation(description: "recommendation request started")
            let h = RecommendationHarness(started: [started])
            defer { h.close() }
            let authentication = startOperation {
                if restoring { await h.auth.restoreSession() }
                else { await h.auth.login(name: "alice", password: "test-password") }
            }
            defer { authentication.task.cancel() }
            try await awaitPending { restoring ? h.loginAPI.hasPendingRestore : h.loginAPI.hasPendingLogin }

            XCTAssertTrue(h.service.isAwaitingAuthentication)
            XCTAssertFalse(h.service.isAvailable)
            await h.service.loadFirst(subtitle: 0)
            await h.service.loadFirstIfNeeded(subtitle: 0)
            await h.service.goToPage(2, subtitle: 0)
            await h.service.ensureSynced()
            XCTAssertEqual(h.service.state, .idle)
            XCTAssertTrue(h.wire.requests.isEmpty, "认证未完成时不能发送推荐或列表发现请求")

            if restoring { XCTAssertTrue(h.loginAPI.resumeRestore(.success(try restoredUser()))) }
            else { XCTAssertTrue(h.loginAPI.resumeLogin(.success(try loggedInUser()))) }
            await fulfillment(of: [authentication.finished], timeout: 2)
            XCTAssertEqual(h.auth.state, .authenticated)
            XCTAssertFalse(h.service.isAwaitingAuthentication)

            let loading = startOperation { await h.service.loadFirstIfNeeded(subtitle: 1) }
            defer { loading.task.cancel() }
            await fulfillment(of: [started], timeout: 2)
            XCTAssertEqual(h.service.state, .loading)

            // 模拟 Home 比 Root 的账户同步先发起推荐；同步不能作废该请求。
            let sync = startOperation { await h.service.ensureSynced() }
            defer { sync.task.cancel() }
            await fulfillment(of: [sync.finished], timeout: 2)
            XCTAssertEqual(h.service.state, .loading)
            XCTAssertEqual(h.service.markedDiscoverState, .notFound)
            XCTAssertTrue(h.wire.respond(0, json: works(id: 1)))
            await fulfillment(of: [loading.finished], timeout: 2)
            XCTAssertEqual(h.service.state, .loaded)
            XCTAssertEqual(h.service.works.map(\.id), [1])
            XCTAssertEqual(h.service.currentPage, 1)
            XCTAssertEqual(h.service.totalCount, 1)
            XCTAssertEqual(h.wire.recommendationRequests.count, 1)
            XCTAssertEqual(h.wire.recommendationRequests.first?.httpMethod, "POST")
            XCTAssertEqual(h.wire.recommendationRequests.first?.value(forHTTPHeaderField: "Authorization"),
                           restoring ? "Bearer saved-token" : "Bearer login-token")
        }
    }

    func testFailedFirstPageCanRecoverThroughSameLoadingEntry() async throws {
        let firstStarted = expectation(description: "failing request started")
        let retryStarted = expectation(description: "retry request started")
        let h = RecommendationHarness(started: [firstStarted, retryStarted])
        defer { h.close() }
        try await login(h)
        let first = startOperation { await h.service.loadFirstIfNeeded(subtitle: 0) }
        defer { first.task.cancel() }
        await fulfillment(of: [firstStarted], timeout: 2)
        XCTAssertTrue(h.wire.respond(0, status: 400, json: "{}"))
        await fulfillment(of: [first.finished], timeout: 2)
        guard case .error = h.service.state else { return XCTFail("失败必须可见，不能伪装成已加载") }
        XCTAssertTrue(h.service.works.isEmpty)

        let retry = startOperation { await h.service.loadFirstIfNeeded(subtitle: 0) }
        defer { retry.task.cancel() }
        await fulfillment(of: [retryStarted], timeout: 2)
        XCTAssertTrue(h.wire.respond(1, json: works(id: 2)))
        await fulfillment(of: [retry.finished], timeout: 2)
        XCTAssertEqual(h.service.state, .loaded)
        XCTAssertEqual(h.service.works.map(\.id), [2])
        XCTAssertEqual(h.service.currentPage, 1)
        XCTAssertEqual(h.wire.recommendationRequests.count, 2)
    }

    func testLogoutAndSameAccountReloginDiscardOldSuccessAndFailure() async throws {
        for relogin in [false, true] {
            for staleStatus in [200, 400] {
                let oldStarted = expectation(description: "old session request started")
                let started = relogin
                    ? [oldStarted, expectation(description: "new session request started")]
                    : [oldStarted]
                let h = RecommendationHarness(started: started)
                defer { h.close() }
                try await login(h)
                let revision = h.auth.sessionRevision
                let old = startOperation { await h.service.loadFirstIfNeeded(subtitle: 0) }
                defer { old.task.cancel() }
                await fulfillment(of: [oldStarted], timeout: 2)
                h.auth.logout()

                if relogin {
                    // 同名且同 recommenderUuid，只有会话代次能区分新旧请求。
                    try await login(h)
                    let fresh = startOperation { await h.service.loadFirstIfNeeded(subtitle: 0) }
                    defer { fresh.task.cancel() }
                    await fulfillment(of: [started[1]], timeout: 2)
                    XCTAssertTrue(h.wire.respond(1, json: works(id: 2)))
                    await fulfillment(of: [fresh.finished], timeout: 2)
                    XCTAssertEqual(h.service.state, .loaded)
                    XCTAssertEqual(h.service.works.map(\.id), [2])
                } else {
                    await h.service.ensureSynced()
                    XCTAssertEqual(h.service.state, .unavailable)
                    XCTAssertTrue(h.service.works.isEmpty)
                }
                XCTAssertNotEqual(h.auth.sessionRevision, revision)
                let committedState = h.service.state
                let committedIDs = h.service.works.map(\.id)
                let committedCovers = h.service.coverURLs
                XCTAssertTrue(h.wire.respond(0, status: staleStatus, json: works(id: 1)))
                await fulfillment(of: [old.finished], timeout: 2)
                XCTAssertEqual(h.service.state, committedState)
                XCTAssertEqual(h.service.works.map(\.id), committedIDs)
                XCTAssertEqual(h.service.coverURLs, committedCovers)
                XCTAssertEqual(h.auth.state, relogin ? .authenticated : .loggedOut)
            }
        }
    }

    func testOfflineRestorePreservesCredentialsAndRecoversOnlyAfterSuccessfulValidation() async throws {
        let started = expectation(description: "recommendation after restored connectivity")
        let h = RecommendationHarness(started: [started])
        defer { h.close() }
        let offlineRestore = startOperation { await h.auth.restoreSession() }
        defer { offlineRestore.task.cancel() }
        try await awaitPending { h.loginAPI.hasPendingRestore }
        XCTAssertTrue(h.loginAPI.resumeRestore(.failure(AsmrAPIError.transport(URLError(.notConnectedToInternet)))))
        await fulfillment(of: [offlineRestore.finished], timeout: 2)
        XCTAssertEqual(h.auth.state, .restoring)
        XCTAssertTrue(h.auth.isOffline)
        XCTAssertNil(h.auth.user)
        XCTAssertNil(h.auth.authenticatedSessionKey)
        XCTAssertNotNil(h.auth.errorMessage)
        XCTAssertEqual(try h.keychain.readToken(), "saved-token")
        await h.service.loadFirst(subtitle: 0)
        await h.service.loadFirstIfNeeded(subtitle: 0)
        await h.service.goToPage(2, subtitle: 0)
        XCTAssertTrue(h.service.isAwaitingAuthentication)
        XCTAssertEqual(h.service.state, .idle)
        XCTAssertTrue(h.wire.requests.isEmpty)

        let revision = h.auth.sessionRevision
        let retryRestore = startOperation { await h.auth.restoreSession() }
        defer { retryRestore.task.cancel() }
        try await awaitPending { h.loginAPI.hasPendingRestore }
        XCTAssertFalse(h.auth.isOffline)
        XCTAssertTrue(h.loginAPI.resumeRestore(.success(try restoredUser())))
        await fulfillment(of: [retryRestore.finished], timeout: 2)
        XCTAssertGreaterThan(h.auth.sessionRevision, revision)
        XCTAssertEqual(h.auth.state, .authenticated)
        XCTAssertNil(h.auth.errorMessage)
        let loading = startOperation { await h.service.loadFirstIfNeeded(subtitle: 0) }
        defer { loading.task.cancel() }
        await fulfillment(of: [started], timeout: 2)
        XCTAssertTrue(h.wire.respond(0, json: works(id: 3)))
        await fulfillment(of: [loading.finished], timeout: 2)
        XCTAssertEqual(h.service.state, .loaded)
        XCTAssertEqual(h.service.works.map(\.id), [3])
        XCTAssertEqual(h.wire.recommendationRequests.count, 1)
    }

    func testCancelledFirstRequestsReturnToIdleAndCanReloadForBothFeeds() async throws {
        for publicFeed in [false, true] {
            let started = (0..<2).map { expectation(description: "first load or retry \($0)") }
            let h = RecommendationHarness(started: started)
            defer { h.close() }
            if !publicFeed { try await login(h) }
            let load: () async -> Void = {
                if publicFeed { await h.publicService.loadFirstIfNeeded(subtitle: 0) }
                else { await h.service.loadFirstIfNeeded(subtitle: 0) }
            }
            let cancelled = startOperation { await load() }
            await fulfillment(of: [started[0]], timeout: 2)
            cancelled.task.cancel()
            await fulfillment(of: [cancelled.finished], timeout: 2)
            assertSnapshot(h, publicFeed: publicFeed, loaded: false, ids: [], page: 1)

            let retry = startOperation { await load() }
            defer { retry.task.cancel() }
            await fulfillment(of: [started[1]], timeout: 2)
            XCTAssertTrue(h.wire.respond(1, json: works(id: 4)))
            await fulfillment(of: [retry.finished], timeout: 2)
            assertSnapshot(h, publicFeed: publicFeed, loaded: true, ids: [4], page: 1)
        }
    }

    func testCancelledRefreshAndPageChangesPreserveExistingPageAndCanRetry() async throws {
        for publicFeed in [false, true] {
            let actions = publicFeed ? ["refresh", "page", "pageSize"] : ["refresh", "page"]
            for action in actions {
                let started = (0..<4).map { expectation(description: "pagination request \($0)") }
                let h = RecommendationHarness(started: started)
                defer { h.close() }
                if !publicFeed { try await login(h) }
                let first = startOperation {
                    if publicFeed { await h.publicService.loadFirst(subtitle: 0) }
                    else { await h.service.loadFirst(subtitle: 0) }
                }
                defer { first.task.cancel() }
                await fulfillment(of: [started[0]], timeout: 2)
                XCTAssertTrue(h.wire.respond(0, json: works(id: 1, total: 60)))
                await fulfillment(of: [first.finished], timeout: 2)
                let second = startOperation {
                    if publicFeed { await h.publicService.goToPage(2, subtitle: 0) }
                    else { await h.service.goToPage(2, subtitle: 0) }
                }
                defer { second.task.cancel() }
                await fulfillment(of: [started[1]], timeout: 2)
                XCTAssertTrue(h.wire.respond(1, json: works(id: 2, page: 2, total: 60)))
                await fulfillment(of: [second.finished], timeout: 2)
                assertSnapshot(h, publicFeed: publicFeed, loaded: true, ids: [2], page: 2)
                let covers = publicFeed ? h.publicService.coverURLs : h.service.coverURLs
                let change: () async -> Void = {
                    if publicFeed {
                        if action == "refresh" { await h.publicService.loadFirst(subtitle: 0) }
                        else if action == "page" { await h.publicService.goToPage(3, subtitle: 0) }
                        else { await h.publicService.changePageSize(10, subtitle: 0) }
                    } else if action == "refresh" {
                        await h.service.loadFirst(subtitle: 0)
                    } else {
                        await h.service.goToPage(3, subtitle: 0)
                    }
                }
                let cancelled = startOperation { await change() }
                await fulfillment(of: [started[2]], timeout: 2)
                cancelled.task.cancel()
                await fulfillment(of: [cancelled.finished], timeout: 2)
                assertSnapshot(h, publicFeed: publicFeed, loaded: true, ids: [2], page: 2)
                XCTAssertEqual(publicFeed ? h.publicService.pageSize : h.service.pageSize, 20)
                XCTAssertEqual(publicFeed ? h.publicService.coverURLs : h.service.coverURLs, covers)

                let retry = startOperation { await change() }
                defer { retry.task.cancel() }
                await fulfillment(of: [started[3]], timeout: 2)
                let page = action == "page" ? 3 : 1
                let size = action == "pageSize" ? 10 : 20
                XCTAssertTrue(h.wire.respond(3, json: works(id: 3, page: page, pageSize: size, total: 60)))
                await fulfillment(of: [retry.finished], timeout: 2)
                assertSnapshot(h, publicFeed: publicFeed, loaded: true, ids: [3], page: page)
                XCTAssertEqual(publicFeed ? h.publicService.pageSize : h.service.pageSize, size)
            }
        }
    }

    func testCancelledPublicFailureRetryKeepsRetryContextUsable() async {
        let started = (0..<3).map { expectation(description: "public failure and retries \($0)") }
        let h = RecommendationHarness(started: started)
        defer { h.close() }
        let first = startOperation { await h.publicService.loadFirst(subtitle: 1) }
        defer { first.task.cancel() }
        await fulfillment(of: [started[0]], timeout: 2)
        XCTAssertTrue(h.wire.respond(0, status: 400, json: "{}"))
        await fulfillment(of: [first.finished], timeout: 2)
        guard case .error = h.publicService.state else { return XCTFail("应保存失败上下文") }
        let cancelled = startOperation { await h.publicService.retry(subtitle: 1) }
        await fulfillment(of: [started[1]], timeout: 2)
        cancelled.task.cancel()
        await fulfillment(of: [cancelled.finished], timeout: 2)
        XCTAssertEqual(h.publicService.state, .idle)
        let retry = startOperation { await h.publicService.retry(subtitle: 1) }
        defer { retry.task.cancel() }
        await fulfillment(of: [started[2]], timeout: 2)
        XCTAssertTrue(h.wire.respond(2, json: works(id: 5)))
        await fulfillment(of: [retry.finished], timeout: 2)
        assertSnapshot(h, publicFeed: true, loaded: true, ids: [5], page: 1)
        let requests = h.wire.recommendationRequests
        guard requests.count == 3 else { return XCTFail("应完成失败、取消重试与成功重试三个请求") }
        XCTAssertEqual(requests[0].url, requests[1].url)
        XCTAssertEqual(requests[1].url, requests[2].url, "取消后重试仍应复用原 seed 和筛选参数")
    }

    func testAutomaticEntryPreservesPageAndTracksFilterFromManualRetryResults() async throws {
        for publicFeed in [false, true] {
            let requestCount = publicFeed ? 5 : 6
            let started = (0..<requestCount).map { expectation(description: "filter request \($0)") }
            let h = RecommendationHarness(started: started)
            defer { h.close() }
            if !publicFeed { try await login(h) }
            let automaticLoad: (Int) async -> Void = { subtitle in
                if publicFeed { await h.publicService.loadFirstIfNeeded(subtitle: subtitle) }
                else { await h.service.loadFirstIfNeeded(subtitle: subtitle) }
            }
            let first = startOperation { await automaticLoad(0) }
            defer { first.task.cancel() }
            await fulfillment(of: [started[0]], timeout: 2)
            XCTAssertTrue(h.wire.respond(0, json: works(id: 1, total: 60)))
            await fulfillment(of: [first.finished], timeout: 2)
            let second = startOperation {
                if publicFeed { await h.publicService.goToPage(2, subtitle: 0) }
                else { await h.service.goToPage(2, subtitle: 0) }
            }
            defer { second.task.cancel() }
            await fulfillment(of: [started[1]], timeout: 2)
            XCTAssertTrue(h.wire.respond(1, json: works(id: 2, page: 2, total: 60)))
            await fulfillment(of: [second.finished], timeout: 2)
            let reappear = startOperation { await automaticLoad(0) }
            defer { reappear.task.cancel() }
            await fulfillment(of: [reappear.finished], timeout: 2)
            XCTAssertEqual(h.wire.recommendationRequests.count, 2)
            assertSnapshot(h, publicFeed: publicFeed, loaded: true, ids: [2], page: 2)

            let changedFilter = startOperation { await automaticLoad(1) }
            defer { changedFilter.task.cancel() }
            await fulfillment(of: [started[2]], timeout: 2)
            XCTAssertTrue(h.wire.respond(2, status: 400, json: "{}"))
            await fulfillment(of: [changedFilter.finished], timeout: 2)
            if publicFeed {
                guard case .error = h.publicService.state else { return XCTFail("筛选加载失败应可重试") }
            } else {
                guard case .error = h.service.state else { return XCTFail("筛选加载失败应可重试") }
            }
            let manualRetry = startOperation {
                if publicFeed { await h.publicService.retry(subtitle: 1) }
                else { await h.service.loadFirst(subtitle: 1) }
            }
            defer { manualRetry.task.cancel() }
            await fulfillment(of: [started[3]], timeout: 2)
            XCTAssertTrue(h.wire.respond(3, json: works(id: 3, total: 60)))
            await fulfillment(of: [manualRetry.finished], timeout: 2)
            assertSnapshot(h, publicFeed: publicFeed, loaded: true, ids: [3], page: 1)

            // 手动重试提交的是筛选 1；返回筛选 0 必须重新加载，不能复用旧的自动入口标记。
            let originalFilter = startOperation { await automaticLoad(0) }
            defer { originalFilter.task.cancel() }
            await fulfillment(of: [started[4]], timeout: 2)
            XCTAssertTrue(h.wire.respond(4, json: works(id: 4, total: 60)))
            await fulfillment(of: [originalFilter.finished], timeout: 2)
            assertSnapshot(h, publicFeed: publicFeed, loaded: true, ids: [4], page: 1)
            let unchangedFilter = startOperation { await automaticLoad(0) }
            defer { unchangedFilter.task.cancel() }
            await fulfillment(of: [unchangedFilter.finished], timeout: 2)
            XCTAssertEqual(h.wire.recommendationRequests.count, 5)

            if !publicFeed {
                h.auth.logout()
                try await login(h)
                let newSession = startOperation { await automaticLoad(0) }
                defer { newSession.task.cancel() }
                await fulfillment(of: [started[5]], timeout: 2)
                XCTAssertTrue(h.wire.respond(5, json: works(id: 5)))
                await fulfillment(of: [newSession.finished], timeout: 2)
                assertSnapshot(h, publicFeed: false, loaded: true, ids: [5], page: 1)
                XCTAssertEqual(h.wire.recommendationRequests.count, 6)
            }
        }
    }

    private func assertSnapshot(_ h: RecommendationHarness, publicFeed: Bool, loaded: Bool, ids: [Int], page: Int,
                                file: StaticString = #filePath, line: UInt = #line) {
        if publicFeed {
            XCTAssertEqual(h.publicService.state, loaded ? .loaded : .idle, file: file, line: line)
            XCTAssertEqual(h.publicService.works.map(\.id), ids, file: file, line: line)
            XCTAssertEqual(h.publicService.currentPage, page, file: file, line: line)
        } else {
            XCTAssertEqual(h.service.state, loaded ? .loaded : .idle, file: file, line: line)
            XCTAssertEqual(h.service.works.map(\.id), ids, file: file, line: line)
            XCTAssertEqual(h.service.currentPage, page, file: file, line: line)
        }
    }

    private func startOperation(_ operation: @escaping @MainActor () async -> Void)
        -> (task: Task<Void, Never>, finished: XCTestExpectation) {
        let finished = expectation(description: "operation completed")
        let task = Task { await operation(); finished.fulfill() }
        return (task, finished)
    }

    private func login(_ h: RecommendationHarness) async throws {
        let pending = startOperation { await h.auth.login(name: "alice", password: "test-password") }
        defer { pending.task.cancel() }
        try await awaitPending { h.loginAPI.hasPendingLogin }
        XCTAssertTrue(h.loginAPI.resumeLogin(.success(try loggedInUser())))
        await fulfillment(of: [pending.finished], timeout: 2)
        XCTAssertEqual(h.auth.state, .authenticated)
    }

    private func awaitPending(_ pending: () -> Bool) async throws {
        for _ in 0..<200 {
            if pending() { return }
            await Task.yield()
        }
        throw RecommendationTestError.pendingTimeout
    }

    private func loggedInUser() throws -> EndpointBoundResponse<LoginResponse> {
        let json = #"{"token":"login-token","user":{"name":"alice","loggedIn":true,"recommenderUuid":"alice-recommendations"}}"#
        return EndpointBoundResponse(value: try JSONDecoder().decode(LoginResponse.self, from: Data(json.utf8)),
                                     endpoint: EndpointID.official.endpoint)
    }

    private func restoredUser() throws -> EndpointBoundResponse<AuthMeResponse> {
        let json = #"{"auth":true,"user":{"name":"alice","loggedIn":true,"recommenderUuid":"alice-recommendations"}}"#
        return EndpointBoundResponse(value: try JSONDecoder().decode(AuthMeResponse.self, from: Data(json.utf8)),
                                     endpoint: EndpointID.official.endpoint)
    }

    private func works(id: Int, page: Int = 1, pageSize: Int = 20, total: Int = 1) -> String {
        #"{"works":[{"id":\#(id),"title":"work \#(id)"}],"pagination":{"currentPage":\#(page),"pageSize":\#(pageSize),"totalCount":\#(total)}}"#
    }
}

private enum RecommendationTestError: Error { case pendingTimeout }

@MainActor
private final class RecommendationHarness {
    let wire: RecommendationWire
    let session: URLSession
    let keychain = FakeKeychain(token: "saved-token")
    let loginAPI: FakeAuthAPI
    let auth: AuthSession
    let service: RecommendationService
    let publicService: PublicRecommendationService

    init(started: [XCTestExpectation]) {
        wire = RecommendationWire(started: started)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RecommendationURLProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Recommendation-Test": wire.identifier]
        configuration.timeoutIntervalForRequest = 3
        configuration.timeoutIntervalForResource = 3
        session = URLSession(configuration: configuration)
        let client = APIClient(session: session)
        loginAPI = FakeAuthAPI(client: client)
        auth = AuthSession(api: loginAPI, keychain: keychain)
        let api = AsmrAPI(client: client)
        service = RecommendationService(api: api, auth: auth)
        publicService = PublicRecommendationService(api: api)
    }

    func close() {
        loginAPI.resumeLogin(.failure(CancellationError()))
        loginAPI.resumeRestore(.failure(CancellationError()))
        session.invalidateAndCancel()
        RecommendationURLProtocol.remove(wire)
    }
}

/// 按 session header 隔离测试；推荐请求只由测试手动完成，列表发现返回空列表。
private final class RecommendationWire: @unchecked Sendable {
    let identifier = UUID().uuidString
    private let lock = NSLock()
    private let started: [XCTestExpectation]
    private var recorded: [URLRequest] = []
    private var recommendations: [URLRequest] = []
    private var pending: [Int: RecommendationURLProtocol] = [:]
    var requests: [URLRequest] { lock.lock(); defer { lock.unlock() }; return recorded }
    var recommendationRequests: [URLRequest] { lock.lock(); defer { lock.unlock() }; return recommendations }

    init(started: [XCTestExpectation]) {
        self.started = started
        RecommendationURLProtocol.register(self)
    }

    func receive(_ request: RecommendationURLProtocol) {
        lock.lock()
        recorded.append(request.request)
        if request.request.url?.path == "/api/recommender/recommend-for-user" || request.request.url?.path == "/api/works" {
            let index = recommendations.count
            recommendations.append(request.request)
            pending[index] = request
            lock.unlock()
            if started.indices.contains(index) { started[index].fulfill() }
        } else {
            lock.unlock()
            if request.request.url?.path == "/api/playlist/get-playlists" {
                request.deliver(status: 200, json: #"{"playlists":[],"pagination":{"currentPage":1,"pageSize":50,"totalCount":0}}"#)
            } else {
                request.deliver(status: 400, json: "{}")
            }
        }
    }

    func respond(_ index: Int, status: Int = 200, json: String) -> Bool {
        lock.lock()
        let request = pending.removeValue(forKey: index)
        lock.unlock()
        guard let request else { return false }
        request.deliver(status: status, json: json)
        return true
    }

    func stop(_ request: RecommendationURLProtocol) {
        lock.lock(); defer { lock.unlock() }
        pending = pending.filter { $0.value !== request }
    }
}

private final class RecommendationURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private static var wires: [String: RecommendationWire] = [:]
    private var wire: RecommendationWire?
    private let completionLock = NSLock()
    private var completed = false

    static func register(_ wire: RecommendationWire) {
        lock.lock(); defer { lock.unlock() }; wires[wire.identifier] = wire
    }
    static func remove(_ wire: RecommendationWire) {
        lock.lock(); defer { lock.unlock() }; wires.removeValue(forKey: wire.identifier)
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock()
        let wire = request.value(forHTTPHeaderField: "X-Recommendation-Test").flatMap { Self.wires[$0] }
        Self.lock.unlock()
        guard let wire else { client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable)); return }
        self.wire = wire
        wire.receive(self)
    }
    func deliver(status: Int, json: String) {
        completionLock.lock()
        guard !completed else { completionLock.unlock(); return }
        completed = true
        completionLock.unlock()
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                             headerFields: ["Content-Type": "application/json"]) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {
        completionLock.lock(); completed = true; completionLock.unlock()
        wire?.stop(self)
    }
}
