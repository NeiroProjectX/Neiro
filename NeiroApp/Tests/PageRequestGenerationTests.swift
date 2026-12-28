import XCTest
@testable import Neiro

/// 真正通过 APIClient/AsmrAPI 发起请求，手动反转完成顺序。
/// 每个 fixture 独占 host，测试之间不会共享响应或依赖墙钟延迟。
private final class UIRequestGate: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [URLProtocol] = []
    let started: [XCTestExpectation]

    init(started: [XCTestExpectation]) { self.started = started }

    func enqueue(_ request: URLProtocol) {
        lock.lock()
        let index = requests.count
        requests.append(request)
        lock.unlock()
        if index < started.count { started[index].fulfill() }
    }

    func request(at index: Int) -> URLRequest? {
        lock.lock(); defer { lock.unlock() }
        return requests.indices.contains(index) ? requests[index].request : nil
    }

    func respond(_ index: Int, json: String, fails: Bool = false, status: Int? = nil) {
        lock.lock()
        let request = requests.indices.contains(index) ? requests[index] : nil
        lock.unlock()
        guard let request else { XCTFail("请求尚未到达"); return }
        Self.finish(request, json: json, status: status ?? (fails ? 400 : 200))
    }

    static func finish(_ request: URLProtocol, json: String, status: Int = 200) {
        let response = HTTPURLResponse(url: request.request.url!, statusCode: status,
                                       httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        request.client?.urlProtocol(request, didReceive: response, cacheStoragePolicy: .notAllowed)
        request.client?.urlProtocol(request, didLoad: Data(json.utf8))
        request.client?.urlProtocolDidFinishLoading(request)
    }
}

private final class UIControlledURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var gates: [String: UIRequestGate] = [:]

    static func register(_ gate: UIRequestGate?, host: String) {
        lock.lock(); defer { lock.unlock() }
        gates[host] = gate
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        if request.url!.path.contains("/tracks/") {
            UIRequestGate.finish(self, json: "[]")
            return
        }
        Self.lock.lock()
        let gateKey = request.value(forHTTPHeaderField: "X-UI-Gate-Key") ?? request.url!.host!
        let gate = Self.gates[gateKey]
        Self.lock.unlock()
        guard let gate else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        gate.enqueue(self)
    }
    override func stopLoading() {}
}

@MainActor
private final class UIImmediateAuthAPI: AuthSessionAPI {
    let client: APIClient
    init(client: APIClient) { self.client = client }

    func loginWithEndpoint(name: String, password: String) async throws -> EndpointBoundResponse<LoginResponse> {
        let response = try JSONDecoder().decode(LoginResponse.self,
            from: Data(#"{"token":"test-token","user":{"name":"\#(name)","loggedIn":true}}"#.utf8))
        return EndpointBoundResponse(value: response, endpoint: EndpointID.official.endpoint)
    }

    func getCurrentUserWithEndpoint() async throws -> EndpointBoundResponse<AuthMeResponse> {
        throw URLError(.unsupportedURL)
    }
}

@MainActor
final class PageRequestGenerationTests: XCTestCase {
    private struct State: Equatable {
        let titles: [String]
        let loading: Bool
        let error: String?
    }

    private func exerciseLatestWins(kind: String, olderFails: Bool, newerFails: Bool, olderFinishesFirst: Bool) async throws {
        let host = UUID().uuidString.lowercased() + ".test"
        let firstStarted = expectation(description: "旧请求已发出")
        let secondStarted = expectation(description: "新请求已发出")
        let gate = UIRequestGate(started: [firstStarted, secondStarted])
        UIControlledURLProtocol.register(gate, host: host)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [UIControlledURLProtocol.self]
        config.timeoutIntervalForRequest = 3
        config.timeoutIntervalForResource = 3
        let session = URLSession(configuration: config)
        defer {
            session.invalidateAndCancel()
            UIControlledURLProtocol.register(nil, host: host)
        }
        let api = AsmrAPI(client: APIClient(baseURL: URL(string: "https://" + host)!, session: session))
        let decoder = JSONDecoder()
        let load: () async -> Void
        let changeFilter: () -> Void
        let state: () -> State
        switch kind {
        case "home":
            let vm = HomeViewModel(api: api)
            vm.order = .random
            load = { await vm.loadFirst() }
            changeFilter = { vm.subtitle = true }
            state = { State(titles: vm.works.map(\.title), loading: vm.isLoading, error: vm.error) }
        case "tag":
            let tag = try decoder.decode(Tag.self, from: Data(#"{"id":1,"name":"tag"}"#.utf8))
            let vm = TagWorksViewModel(tag: tag, api: api)
            load = { await vm.loadFirst() }
            changeFilter = { vm.subtitle = true }
            state = { State(titles: vm.works.map(\.title), loading: vm.isLoading, error: vm.error) }
        case "va":
            let va = try decoder.decode(Va.self, from: Data(#"{"id":"1","name":"va"}"#.utf8))
            let vm = VaWorksViewModel(va: va, api: api)
            load = { await vm.loadFirst() }
            changeFilter = { vm.subtitle = true }
            state = { State(titles: vm.works.map(\.title), loading: vm.isLoading, error: vm.error) }
        case "circle":
            let vm = CircleWorksViewModel(circle: Work.Circle(id: 1, title: "circle"), api: api)
            load = { await vm.loadFirst() }
            changeFilter = { vm.subtitle = true }
            state = { State(titles: vm.works.map(\.title), loading: vm.isLoading, error: vm.error) }
        default:
            let work = try decoder.decode(Work.self, from: Data(#"{"id":1,"title":"initial"}"#.utf8))
            let vm = WorkDetailViewModel(work: work, api: api)
            load = { await vm.load() }
            changeFilter = {}
            state = { State(titles: [vm.work?.title ?? ""], loading: vm.isLoading, error: vm.error) }
        }
        let older = Task { await load() }
        defer { older.cancel() }
        await fulfillment(of: [firstStarted], timeout: 2)
        changeFilter()
        let newer = Task { await load() }
        defer { newer.cancel() }
        await fulfillment(of: [secondStarted], timeout: 2)
        let payload: (String) -> String = { title in
            let work = #"{"id":1,"title":"\#(title)"}"#
            return kind == "detail" ? work : #"{"works":[\#(work)],"pagination":{"currentPage":1,"pageSize":20,"totalCount":1}}"#
        }
        if olderFinishesFirst {
            gate.respond(0, json: payload("old"), fails: olderFails)
            await older.value
            XCTAssertTrue(state().loading, "旧请求完成不能清除新请求的 loading")
            XCTAssertNil(state().error, "旧错误不能在新请求进行中出现")
            XCTAssertFalse(state().titles.contains("old"))
        }
        gate.respond(1, json: payload("new"), fails: newerFails)
        await newer.value
        let committed = state()
        XCTAssertFalse(committed.loading)
        XCTAssertEqual(committed.error != nil, newerFails)
        if !newerFails { XCTAssertEqual(committed.titles, ["new"]) }
        if !olderFinishesFirst {
            gate.respond(0, json: payload("old"), fails: olderFails)
            await older.value
        }
        XCTAssertEqual(state(), committed, "\(kind)：旧成功/错误不得覆盖新数据、错误或 loading")
    }

    func testFiltersAndDetailRejectAllStaleSuccessErrorCombinations() async throws {
        for kind in ["home", "tag", "va", "circle", "detail"] {
            for olderFails in [false, true] {
                for newerFails in [false, true] {
                    for olderFinishesFirst in [false, true] {
                        try await exerciseLatestWins(kind: kind, olderFails: olderFails,
                                                     newerFails: newerFails, olderFinishesFirst: olderFinishesFirst)
                    }
                }
            }
        }
    }

    func testHomeDefaultRandomBatchPaginationRefreshAndPersonalRatingRequests() async throws {
        let host = UUID().uuidString.lowercased() + ".test"
        let started = (0..<8).map { expectation(description: "home request \($0)") }
        let gate = UIRequestGate(started: started)
        UIControlledURLProtocol.register(gate, host: host)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [UIControlledURLProtocol.self]
        config.timeoutIntervalForResource = 3
        let session = URLSession(configuration: config)
        defer {
            session.invalidateAndCancel()
            UIControlledURLProtocol.register(nil, host: host)
        }
        let client = APIClient(baseURL: URL(string: "https://" + host)!, session: session)
        client.configureAuth(tokenProvider: { "home-test-token" }, onUnauthorized: {})
        let vm = HomeViewModel(api: AsmrAPI(client: client))
        XCTAssertEqual(vm.order, .createdAt)
        XCTAssertEqual(vm.sort, .desc)

        @MainActor
        func request(_ index: Int, operation: @escaping @MainActor () async -> Void) async throws -> URLRequest {
            let loading = Task { await operation() }
            defer { loading.cancel() }
            await fulfillment(of: [started[index]], timeout: 2)
            let request = try XCTUnwrap(gate.request(at: index))
            let items = URLComponents(url: try XCTUnwrap(request.url), resolvingAgainstBaseURL: false)?.queryItems ?? []
            let page = items.first { $0.name == "page" }?.value ?? "1"
            let size = items.first { $0.name == "pageSize" }?.value ?? "20"
            gate.respond(index, json: #"{"works":[{"id":\#(index + 1),"title":"batch"}],"pagination":{"currentPage":\#(page),"pageSize":\#(size),"totalCount":100}}"#)
            await loading.value
            XCTAssertNil(vm.error)
            return request
        }

        func value(_ name: String, in request: URLRequest) -> String? {
            URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value
        }

        let initial = try await request(0) { await vm.bootstrap() }
        XCTAssertEqual(value("order", in: initial), "create_date")
        XCTAssertEqual(value("sort", in: initial), "desc")
        XCTAssertNil(initial.value(forHTTPHeaderField: "Authorization"))
        let random = try await request(1) { await vm.selectOrder(.random) }
        XCTAssertEqual(value("order", in: random), "random")
        let secondPage = try await request(2) { await vm.goToPage(2) }
        XCTAssertEqual(value("seed", in: secondPage), value("seed", in: random))
        XCTAssertEqual(value("page", in: secondPage), "2")
        let resized = try await request(3) { await vm.changePageSize(10) }
        XCTAssertEqual(value("seed", in: resized), value("seed", in: random))
        XCTAssertEqual(value("page", in: resized), "1")
        let repeated = try await request(4) { await vm.selectOrder(.random) }
        XCTAssertNotEqual(value("seed", in: repeated), value("seed", in: random))
        XCTAssertEqual(value("page", in: repeated), "1")
        let refreshed = try await request(5) { await vm.loadFirst() }
        XCTAssertNotEqual(value("seed", in: refreshed), value("seed", in: repeated))
        let personal = try await request(6) { await vm.selectOrder(.userRating) }
        XCTAssertEqual(value("order", in: personal), "rating")
        XCTAssertEqual(personal.value(forHTTPHeaderField: "Authorization"), "Bearer home-test-token")
        let previousIDs = vm.works.map(\.id)
        let cancelled = Task { await vm.loadFirst() }
        await fulfillment(of: [started[7]], timeout: 2)
        cancelled.cancel()
        await cancelled.value
        XCTAssertEqual(vm.works.map(\.id), previousIDs)
        XCTAssertNil(vm.error, "取消不应显示为加载失败")
        XCTAssertFalse(vm.isLoading)
    }

    func testHomeAccountChangesClearPrivateResultsAcrossFeedsAndLatePublicResponses() async throws {
        for scenario in ["recommendation", "failedPublic", "pendingPublic"] {
            for nextAccount in [nil, "alice", "bob"] as [String?] {
                for staleFails in [false, true] where scenario == "pendingPublic" || !staleFails {
                    let host = UUID().uuidString.lowercased() + ".test"
                    let started = (0..<3).map { expectation(description: "\(scenario) request \($0)") }
                    let gate = UIRequestGate(started: started)
                    UIControlledURLProtocol.register(gate, host: host)
                    let config = URLSessionConfiguration.ephemeral
                    config.protocolClasses = [UIControlledURLProtocol.self]
                    config.timeoutIntervalForResource = 3
                    let session = URLSession(configuration: config)
                    defer {
                        session.invalidateAndCancel()
                        UIControlledURLProtocol.register(nil, host: host)
                    }
                    let client = APIClient(baseURL: URL(string: "https://" + host)!, session: session)
                    let auth = AuthSession(api: UIImmediateAuthAPI(client: client), keychain: FakeKeychain())
                    await auth.login(name: "alice", password: "test-password")
                    let vm = HomeViewModel(api: AsmrAPI(client: client))
                    let initial = Task { await vm.selectOrder(.userRating) }
                    defer { initial.cancel() }
                    await fulfillment(of: [started[0]], timeout: 2)
                    gate.respond(0, json: #"{"works":[{"id":1,"title":"Alice private order"}],"pagination":{"currentPage":1,"pageSize":20,"totalCount":60}}"#)
                    await initial.value
                    let secondPage = Task { await vm.goToPage(2) }
                    defer { secondPage.cancel() }
                    await fulfillment(of: [started[1]], timeout: 2)
                    gate.respond(1, json: #"{"works":[{"id":2,"title":"Alice private page"}],"pagination":{"currentPage":2,"pageSize":20,"totalCount":60}}"#)
                    await secondPage.value
                    XCTAssertEqual(vm.currentPage, 2)
                    XCTAssertEqual(vm.works.map(\.id), [2])
                    XCTAssertFalse(vm.coverURLs.isEmpty)

                    var pending: Task<Void, Never>?
                    if scenario == "recommendation" {
                        // 对应主页推荐标签的同步频道切换，保留普通频道缓存。
                        vm.feed = .personalized
                    } else {
                        pending = Task { await vm.selectOrder(.release) }
                        await fulfillment(of: [started[2]], timeout: 2)
                        if scenario == "failedPublic" {
                            gate.respond(2, json: "{}", fails: true)
                            await pending?.value
                            XCTAssertNotNil(vm.error)
                        }
                        XCTAssertEqual(vm.order, .release)
                        XCTAssertEqual(vm.works.map(\.id), [2], "公开请求尚未成功，旧个人列表仍可能驻留")
                    }
                    defer { pending?.cancel() }

                    let originalRevision = auth.sessionRevision
                    auth.logout()
                    XCTAssertNotEqual(auth.sessionRevision, originalRevision)
                    vm.resetForAccountChange(isAuthenticated: auth.state == .authenticated)
                    XCTAssertTrue(vm.works.isEmpty)
                    XCTAssertTrue(vm.coverURLs.isEmpty)
                    XCTAssertEqual(vm.currentPage, 1)
                    XCTAssertEqual(vm.totalCount, 0)
                    XCTAssertNil(vm.error)
                    XCTAssertFalse(vm.isLoading)
                    XCTAssertFalse(vm.hasLoadedOnce)
                    XCTAssertFalse(vm.order.requiresAccount)
                    if let nextAccount {
                        let logoutRevision = auth.sessionRevision
                        await auth.login(name: nextAccount, password: "test-password")
                        XCTAssertNotEqual(auth.sessionRevision, logoutRevision)
                        vm.resetForAccountChange(isAuthenticated: auth.state == .authenticated)
                    }

                    if scenario == "recommendation" {
                        XCTAssertEqual(vm.feed, .personalized, "身份清理不能切换频道")
                        let returning = Task { await vm.changeFeed(.latest) }
                        defer { returning.cancel() }
                        await fulfillment(of: [started[2]], timeout: 2)
                        XCTAssertTrue(vm.works.isEmpty, "返回最新时不能先展示旧账户缓存")
                        gate.respond(2, json: "{}", fails: true)
                        await returning.value
                    } else if scenario == "pendingPublic" {
                        gate.respond(2, json: #"{"works":[{"id":3,"title":"stale public response"}],"pagination":{"currentPage":1,"pageSize":20,"totalCount":60}}"#, fails: staleFails)
                        await pending?.value
                        XCTAssertNil(vm.error, "旧会话的成功和失败都必须被代次隔离")
                        XCTAssertFalse(vm.hasLoadedOnce)
                    }
                    XCTAssertTrue(vm.works.isEmpty)
                    XCTAssertTrue(vm.coverURLs.isEmpty)
                    XCTAssertEqual(vm.currentPage, 1)
                    XCTAssertEqual(vm.totalCount, 0)
                    XCTAssertFalse(vm.isLoading)
                }
            }
        }
    }

    func testDelayedMenuCannotTransferIntentAcrossLogoutOrRelogin() async throws {
        for (offset, nextAccount) in ([nil, "alice", "bob"] as [String?]).enumerated() {
            let workID = 90_000 + offset
            let host = UUID().uuidString.lowercased() + ".test"
            let started = expectation(description: "菜单元数据请求挂起")
            let gate = UIRequestGate(started: [started])
            UIControlledURLProtocol.register(gate, host: host)
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [UIControlledURLProtocol.self]
            config.timeoutIntervalForResource = 3
            let session = URLSession(configuration: config)
            defer {
                session.invalidateAndCancel()
                UIControlledURLProtocol.register(nil, host: host)
            }
            let client = APIClient(baseURL: URL(string: "https://" + host)!, session: session)
            let api = AsmrAPI(client: client)
            let auth = AuthSession(api: UIImmediateAuthAPI(client: client), keychain: FakeKeychain())
            await auth.login(name: "alice", password: "test-password")
            XCTAssertEqual(auth.state, .authenticated)
            let originalRevision = auth.sessionRevision
            let membership = WorkPlaylistMembershipService(api: api, auth: auth)
            let library = UserLibraryService(api: api, auth: auth, membership: membership)
            let panel = FloatingPanelCoordinator()
            let router = WorkContextActionRouter(auth: auth, library: library, floatingPanel: panel, onLogin: {})
            let now = Date()
            let record = WorkPlaybackHistoryRecord(from: WorkPlaybackHistory(
                workID: workID, lastPlayedAt: now, createdAt: now, updatedAt: now))
            let loader = SnapshotWorkMenuLoader(
                playerCachedWork: { _ in nil },
                cachePlayerWork: { _ in },
                recordSnapshotWork: { _ in }
            )
            loader.perform(record: record, action: .mark, api: api, router: router,
                           floatingPanel: panel, onLogin: {})
            await fulfillment(of: [started], timeout: 2)
            auth.logout()
            if let nextAccount { await auth.login(name: nextAccount, password: "test-password") }
            XCTAssertNotEqual(auth.sessionRevision, originalRevision)
            gate.respond(0, json: #"{"id":\#(workID),"title":"work"}"#)
            await loader.actionTask?.value
            XCTAssertFalse(panel.hasActivePresentation, "旧会话点击不得在新身份下呈现业务面板")
            XCTAssertNil(loader.loadingWorkID)
            XCTAssertNil(loader.errorWorkID)
            if nextAccount != nil {
                // 新身份再次点击可复用公共元数据，业务动作仍能正常完成。
                loader.perform(record: record, action: .mark, api: api, router: router,
                               floatingPanel: panel, onLogin: {})
                XCTAssertTrue(panel.hasActivePresentation)
            }
        }
    }

    func testHomeFeedSwitchRestoresCachedOnlineFeedsWithoutSkeletonFlash() async throws {
        let host = UUID().uuidString.lowercased() + ".test"
        let started = (0..<2).map { expectation(description: "feed request \($0)") }
        let gate = UIRequestGate(started: started)
        UIControlledURLProtocol.register(gate, host: host)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [UIControlledURLProtocol.self]
        config.timeoutIntervalForResource = 3
        let session = URLSession(configuration: config)
        defer {
            session.invalidateAndCancel()
            UIControlledURLProtocol.register(nil, host: host)
        }
        let client = APIClient(baseURL: URL(string: "https://" + host)!, session: session)
        let vm = HomeViewModel(api: AsmrAPI(client: client), snapshotStore: nil)
        vm.feed = .latest

        let initial = Task { await vm.loadFirst() }
        await fulfillment(of: [started[0]], timeout: 2)
        gate.respond(0, json: #"{"works":[{"id":1758486,"title":"Latest Work"}],"pagination":{"currentPage":1,"pageSize":20,"totalCount":1}}"#)
        await initial.value
        XCTAssertEqual(vm.works.map(\.id), [1758486])
        XCTAssertFalse(vm.isLoading)

        let toPopular = Task { await vm.changeFeed(.popular) }
        await fulfillment(of: [started[1]], timeout: 2)
        gate.respond(1, json: #"{"works":[{"id":200,"title":"Popular Work"}],"pagination":{"currentPage":1,"pageSize":20,"totalCount":1}}"#)
        await toPopular.value
        XCTAssertEqual(vm.works.map(\.id), [200])

        // 切回已加载过的最新频道时直接从内存恢复列表，不置入 loading 骨架态，也不发起第 3 次重复请求。
        let restoredLatest = vm.beginFeedSwitch(.latest)
        XCTAssertTrue(restoredLatest)
        XCTAssertEqual(vm.feed, .latest)
        XCTAssertFalse(vm.isLoading)
        XCTAssertEqual(vm.works.map(\.id), [1758486])

        // 再切入本地后切回热门同样保留已加载结果。
        XCTAssertTrue(vm.beginFeedSwitch(.local))
        let restoredPopular = vm.beginFeedSwitch(.popular)
        XCTAssertTrue(restoredPopular)
        XCTAssertFalse(vm.isLoading)
        XCTAssertEqual(vm.works.map(\.id), [200])
    }

    func testWorkDetailViewModelMarksNotFoundOn404ForUnindexedStub() async throws {
        let host = UUID().uuidString.lowercased() + ".test"
        let started = expectation(description: "work detail request")
        let gate = UIRequestGate(started: [started])
        UIControlledURLProtocol.register(gate, host: host)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [UIControlledURLProtocol.self]
        config.timeoutIntervalForResource = 3
        let session = URLSession(configuration: config)
        defer {
            session.invalidateAndCancel()
            UIControlledURLProtocol.register(nil, host: host)
        }
        let client = APIClient(baseURL: URL(string: "https://" + host)!, session: session)
        let stub = try Work(id: 1_534_688, title: "RJ01534688", sourceId: "RJ01534688")
        let vm = WorkDetailViewModel(work: stub, api: AsmrAPI(client: client), snapshotStore: nil)

        let task = Task { await vm.load(refreshSource: true) }
        await fulfillment(of: [started], timeout: 2)
        gate.respond(0, json: #"{"error":"Work not found"}"#, status: 404)
        await task.value

        XCTAssertTrue(vm.isWorkNotFound)
        XCTAssertTrue(vm.hasEmptyTreeLoadError)
        XCTAssertFalse(vm.hasLoadedDetailPayload)
        XCTAssertTrue(vm.tracks.isEmpty)
    }

    func testHomeReloadCurrentPagePreservesPageBypassesCacheAndBumpsCoverToken() async throws {
        let host = UUID().uuidString.lowercased() + ".test"
        let started = (0..<3).map { expectation(description: "reload current page request \($0)") }
        let gate = UIRequestGate(started: started)
        UIControlledURLProtocol.register(gate, host: host)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [UIControlledURLProtocol.self]
        config.timeoutIntervalForResource = 3
        let session = URLSession(configuration: config)
        defer {
            session.invalidateAndCancel()
            UIControlledURLProtocol.register(nil, host: host)
        }
        let client = APIClient(baseURL: URL(string: "https://" + host)!, session: session)
        let vm = HomeViewModel(api: AsmrAPI(client: client), snapshotStore: nil)
        vm.feed = .latest

        let page1 = Task { await vm.loadFirst() }
        await fulfillment(of: [started[0]], timeout: 2)
        gate.respond(0, json: #"{"works":[{"id":10,"title":"Page 1 Old"}],"pagination":{"currentPage":1,"pageSize":20,"totalCount":40}}"#)
        await page1.value

        let page2 = Task { await vm.goToPage(2) }
        await fulfillment(of: [started[1]], timeout: 2)
        gate.respond(1, json: #"{"works":[{"id":20,"title":"Page 2 Old"}],"pagination":{"currentPage":2,"pageSize":20,"totalCount":40}}"#)
        await page2.value
        XCTAssertEqual(vm.currentPage, 2)
        let tokenBeforeRefresh = vm.coverReloadToken

        let refreshed = Task { await vm.reloadCurrentPage(bypassSnapshot: true) }
        await fulfillment(of: [started[2]], timeout: 2)
        let reloadReq = try XCTUnwrap(gate.request(at: 2))
        XCTAssertEqual(reloadReq.cachePolicy, .reloadIgnoringLocalCacheData)
        let pageQuery = URLComponents(url: try XCTUnwrap(reloadReq.url), resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "page" }?.value
        XCTAssertEqual(pageQuery, "2")
        gate.respond(2, json: #"{"works":[{"id":20,"title":"Page 2 Fresh"}],"pagination":{"currentPage":2,"pageSize":20,"totalCount":40}}"#)
        await refreshed.value

        XCTAssertEqual(vm.currentPage, 2)
        XCTAssertEqual(vm.works.map(\.title), ["Page 2 Fresh"])
        XCTAssertGreaterThan(vm.coverReloadToken, tokenBeforeRefresh)
    }

    func testSearchApplyRefreshedWorkUpdatesEntryAndCoverReloadToken() async throws {
        let host = UUID().uuidString.lowercased() + ".test"
        let started = expectation(description: "search request")
        let gate = UIRequestGate(started: [started])
        UIControlledURLProtocol.register(gate, host: host)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [UIControlledURLProtocol.self]
        config.timeoutIntervalForResource = 3
        let session = URLSession(configuration: config)
        defer {
            session.invalidateAndCancel()
            UIControlledURLProtocol.register(nil, host: host)
        }
        let client = APIClient(baseURL: URL(string: "https://" + host)!, session: session)
        let vm = SearchViewModel(api: AsmrAPI(client: client))
        vm.draftText = "ear"

        let task = Task { await vm.submit() }
        await fulfillment(of: [started], timeout: 2)
        gate.respond(0, json: #"{"works":[{"id":55,"title":"Old Search Title"}],"pagination":{"currentPage":1,"pageSize":20,"totalCount":1}}"#)
        await task.value

        let initialWork = try XCTUnwrap(vm.results.first)
        let tokenBefore = vm.coverReloadToken(for: initialWork)
        let updated = try JSONDecoder().decode(Work.self, from: Data(#"{"id":55,"title":"Updated Search Title"}"#.utf8))
        vm.applyRefreshedWork(updated)

        XCTAssertEqual(vm.results.first?.title, "Updated Search Title")
        XCTAssertGreaterThan(vm.coverReloadToken(for: updated), tokenBefore)
    }

    func testBeginPageTransitionSetsLoadingSynchronouslyBeforeAsyncGoToPage() async throws {
        let host = UUID().uuidString.lowercased() + ".test"
        let started = (0..<4).map { expectation(description: "sync page transition \($0)") }
        let gate = UIRequestGate(started: started)
        UIControlledURLProtocol.register(gate, host: host)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [UIControlledURLProtocol.self]
        config.timeoutIntervalForResource = 3
        let session = URLSession(configuration: config)
        defer {
            session.invalidateAndCancel()
            UIControlledURLProtocol.register(nil, host: host)
        }
        let client = APIClient(baseURL: URL(string: "https://" + host)!, session: session)
        let api = AsmrAPI(client: client)

        let homeVM = HomeViewModel(api: api, snapshotStore: nil)
        homeVM.feed = .latest
        let homePage1 = Task { await homeVM.loadFirst() }
        await fulfillment(of: [started[0]], timeout: 2)
        gate.respond(0, json: #"{"works":[{"id":1,"title":"Home P1"}],"pagination":{"currentPage":1,"pageSize":20,"totalCount":40}}"#)
        await homePage1.value
        XCTAssertFalse(homeVM.isLoading)

        homeVM.beginPageTransition(to: 2)
        XCTAssertTrue(homeVM.isLoading)
        XCTAssertFalse(homeVM.isRefreshingFromSnapshot)
        XCTAssertEqual(homeVM.currentPage, 2)
        let homePage2 = Task { await homeVM.goToPage(2) }
        await fulfillment(of: [started[1]], timeout: 2)
        gate.respond(1, json: #"{"works":[{"id":2,"title":"Home P2"}],"pagination":{"currentPage":2,"pageSize":20,"totalCount":40}}"#)
        await homePage2.value
        XCTAssertFalse(homeVM.isLoading)
        XCTAssertEqual(homeVM.works.map(\.title), ["Home P2"])

        let searchVM = SearchViewModel(api: api)
        searchVM.draftText = "asmr"
        let searchP1 = Task { await searchVM.submit() }
        await fulfillment(of: [started[2]], timeout: 2)
        gate.respond(2, json: #"{"works":[{"id":10,"title":"Search P1"}],"pagination":{"currentPage":1,"pageSize":20,"totalCount":40}}"#)
        await searchP1.value
        XCTAssertFalse(searchVM.isLoading)

        XCTAssertTrue(searchVM.beginPageTransition())
        XCTAssertTrue(searchVM.isLoading)
        XCTAssertFalse(searchVM.beginPageTransition())
        let searchP2 = Task { await searchVM.goToPage(2, fromPreparedTransition: true) }
        await fulfillment(of: [started[3]], timeout: 2)
        gate.respond(3, json: #"{"works":[{"id":20,"title":"Search P2"}],"pagination":{"currentPage":2,"pageSize":20,"totalCount":40}}"#)
        await searchP2.value
        XCTAssertFalse(searchVM.isLoading)
        XCTAssertEqual(searchVM.results.map(\.title), ["Search P2"])
    }

    func testSelfHostedPageSizeDoesNotPolluteLocalFeedMainSiteOrSearchAfterSourceReset() async throws {
        let suite = "PageRequestGenerationTests.PageSizeIsolation.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let host = UUID().uuidString.lowercased() + ".test"
        let started = (0..<5).map { expectation(description: "pageSize request \($0)") }
        let gate = UIRequestGate(started: started)
        UIControlledURLProtocol.register(gate, host: host)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [UIControlledURLProtocol.self]
        config.httpAdditionalHeaders = ["X-UI-Gate-Key": host]
        config.timeoutIntervalForResource = 3
        let session = URLSession(configuration: config)
        defer {
            session.invalidateAndCancel()
            UIControlledURLProtocol.register(nil, host: host)
        }

        let policy = EndpointRoutingPolicy()
        let baseURL = URL(string: "https://" + host)!
        policy.updateSelfHostedOverride(SelfHostedRouteOverride(
            serverID: UUID(), baseURL: baseURL, displayName: "Self",
            username: nil, requiresAuth: false, bearerToken: nil, cookieHeader: nil
        ))
        let api = AsmrAPI(client: APIClient(baseURL: baseURL, session: session, policy: policy))

        let homeVM = HomeViewModel(api: api, defaults: defaults, snapshotStore: nil)
        homeVM.feed = .latest
        let shLoad = Task { await homeVM.loadFirst() }
        await fulfillment(of: [started[0]], timeout: 2)
        gate.respond(0, json: #"{"works":[{"id":1,"title":"SH 12"}],"pagination":{"currentPage":1,"pageSize":12,"totalCount":36}}"#)
        await shLoad.value
        XCTAssertEqual(homeVM.pageSize, 12, "自建服忽略请求条数返回 12 时须同步分页总数基数")

        // 切入本地频道时不得沿用自建服强制返回的 12
        XCTAssertTrue(homeVM.beginFeedSwitch(.local))
        XCTAssertEqual(homeVM.pageSize, 20)

        // 切回主站并重置数据源后，首页默认分页条数必须回到 20
        policy.updateSelfHostedOverride(nil)
        homeVM.resetForAccountChange(isAuthenticated: false)
        _ = homeVM.beginFeedSwitch(.latest)
        XCTAssertEqual(homeVM.pageSize, 20)
        let mainLoad = Task { await homeVM.loadFirst() }
        await fulfillment(of: [started[1]], timeout: 2)
        let mainReq = try XCTUnwrap(gate.request(at: 1))
        let mainRequestedSize = URLComponents(url: try XCTUnwrap(mainReq.url), resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "pageSize" }?.value
        XCTAssertEqual(mainRequestedSize, "20")
        gate.respond(1, json: #"{"works":[{"id":2,"title":"Main 20"}],"pagination":{"currentPage":1,"pageSize":20,"totalCount":20}}"#)
        await mainLoad.value

        // 搜索页同理：自建返回 12/60 后切回主站需重置；主站响应自身不篡改用户选择的分页大小
        policy.updateSelfHostedOverride(SelfHostedRouteOverride(
            serverID: UUID(), baseURL: baseURL, displayName: "Self",
            username: nil, requiresAuth: false, bearerToken: nil, cookieHeader: nil
        ))
        let searchVM = SearchViewModel(api: api, defaults: defaults)
        searchVM.draftText = "asmr"
        let shSearch = Task { await searchVM.submit() }
        await fulfillment(of: [started[2]], timeout: 2)
        gate.respond(2, json: #"{"works":[{"id":3,"title":"SH Search"}],"pagination":{"currentPage":1,"pageSize":60,"totalCount":60}}"#)
        await shSearch.value
        XCTAssertEqual(searchVM.pageSize, 60)

        policy.updateSelfHostedOverride(nil)
        await searchVM.resetForSourceChange(isAuthenticated: false)
        XCTAssertEqual(searchVM.pageSize, 20)
        searchVM.draftText = "whisper"
        let mainSearch = Task { await searchVM.submit() }
        await fulfillment(of: [started[3]], timeout: 2)
        gate.respond(3, json: #"{"works":[{"id":4,"title":"Main Search"}],"pagination":{"currentPage":1,"pageSize":12,"totalCount":1}}"#)
        await mainSearch.value
        XCTAssertEqual(searchVM.pageSize, 20, "主站未请求变更为 12 时不得覆写默认分页大小")

        let dirVM = SelfHostedDirectoryViewModel(api: api, snapshotStore: nil)
        let dirTask = Task { await dirVM.changePageSize(40) }
        await fulfillment(of: [started[4]], timeout: 2)
        gate.respond(4, json: #"{"items":[],"pagination":{"currentPage":1,"pageSize":40,"totalCount":0}}"#)
        await dirTask.value
        XCTAssertEqual(dirVM.pageSize, 40)
        dirVM.reset()
        XCTAssertEqual(dirVM.pageSize, SelfHostedDirectoryViewModel.defaultPageSize)
    }

    func testSimilarAndCreatorServicesClearAllRejectsCrossSourceInFlightResponses() async throws {
        let firstGateStarted = expectation(description: "similar request starts")
        let host = UUID().uuidString.lowercased() + ".test"
        let gate = UIRequestGate(started: [firstGateStarted])
        UIControlledURLProtocol.register(gate, host: host)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [UIControlledURLProtocol.self]
        config.timeoutIntervalForResource = 3
        let session = URLSession(configuration: config)
        defer {
            session.invalidateAndCancel()
            UIControlledURLProtocol.register(nil, host: host)
        }
        let api = AsmrAPI(client: APIClient(baseURL: URL(string: "https://" + host)!, session: session))
        let similar = SimilarWorksService(api: api)
        let creator = CreatorWorksService(api: api)

        let pendingSimilar = Task { await similar.loadFirst(workID: 1, excludeWorkID: 1) }
        await fulfillment(of: [firstGateStarted], timeout: 2)
        similar.clearAll()
        creator.clearAll()
        gate.respond(0, json: #"{"works":[{"id":99,"title":"Stale Source Work"}],"pagination":{"currentPage":1,"pageSize":20,"totalCount":1}}"#)
        await pendingSimilar.value
        XCTAssertTrue(similar.state(for: 1).works.isEmpty, "切源清缓存后旧源的在途相似作品响应不得写回")
    }
}
