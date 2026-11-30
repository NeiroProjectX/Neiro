import Foundation
import XCTest
@testable import Neiro

@MainActor
final class AuthRequestIsolationTests: XCTestCase {
    private struct Reply: Decodable, Sendable { let count: Int }

    func testOldUnauthorizedResponseCannotClearReconfiguredAuthOrAuthority() async throws {
        for (status, body) in [(401, ""), (500, "jwt expired"), (403, "No authorization token was found")] {
            let started = expectation(description: "old authenticated request sent")
            let fixture = AuthIsolationFixture(onDelayedStart: { started.fulfill() })
            let session = makeSession(fixture)
            defer { session.invalidateAndCancel(); AuthIsolationURLProtocol.remove(fixture) }
            let policy = EndpointRoutingPolicy()
            let client = APIClient(session: session, policy: policy)
            let oldCounter = AuthIsolationCounter()
            let newCounter = AuthIsolationCounter()
            client.configureAuth(tokenProvider: { "old-token" }, onUnauthorized: { await oldCounter.increment() },
                                 authority: EndpointID.official.endpoint)
            let oldRequest = Task { try await client.get("/delayed", as: Reply.self, capability: .accountRead) }
            defer { oldRequest.cancel() }
            await fulfillment(of: [started], timeout: 2)

            client.configureAuth(tokenProvider: { "new-token" }, onUnauthorized: { await newCounter.increment() },
                                 authority: EndpointID.mirror200.endpoint)
            XCTAssertTrue(fixture.respond(status: status, body: body))
            await expectUnauthorized(oldRequest)

            let oldCalls = await oldCounter.count
            let newCalls = await newCounter.count
            XCTAssertEqual(oldCalls, 0)
            XCTAssertEqual(newCalls, 0)
            XCTAssertEqual(policy.currentAuthority(), .mirror200)
            _ = try await client.get("/verify", as: Reply.self, capability: .accountRead)
            XCTAssertEqual(fixture.requests.last?.value(forHTTPHeaderField: "Authorization"), "Bearer new-token")
            XCTAssertEqual(fixture.requests.last?.url?.host, EndpointID.mirror200.endpoint.baseURL.host)
        }
    }

    func testOld401AfterLogoutAndLoginPreservesNewAccountIncludingSameNameLogin() async throws {
        for nextName in ["bob", "alice"] {
            let started = expectation(description: "old session request sent")
            let fixture = AuthIsolationFixture(onDelayedStart: { started.fulfill() })
            let session = makeSession(fixture)
            defer { session.invalidateAndCancel(); AuthIsolationURLProtocol.remove(fixture) }
            let policy = EndpointRoutingPolicy()
            let client = APIClient(session: session, policy: policy)
            let api = IsolationLoginAPI(client: client)
            let keychain = FakeKeychain()
            let auth = AuthSession(api: api, keychain: keychain)
            await auth.login(name: "alice", password: "test-password")
            XCTAssertEqual(auth.state, .authenticated)
            let oldRevision = auth.sessionRevision
            let oldRequest = Task { try await client.get("/delayed", as: Reply.self, capability: .accountRead) }
            defer { oldRequest.cancel() }
            await fulfillment(of: [started], timeout: 2)

            auth.logout()
            api.endpoint = EndpointID.mirror200.endpoint
            await auth.login(name: nextName, password: "test-password")
            let newRevision = auth.sessionRevision
            let newToken = try keychain.readToken()
            XCTAssertNotEqual(oldRevision, newRevision)
            XCTAssertTrue(fixture.respond(status: 401))
            await expectUnauthorized(oldRequest)

            XCTAssertEqual(auth.state, .authenticated)
            XCTAssertEqual(auth.user?.name, nextName)
            XCTAssertEqual(auth.sessionRevision, newRevision)
            XCTAssertEqual(try keychain.readToken(), newToken)
            XCTAssertEqual(policy.currentAuthority(), .mirror200)
            _ = try await client.get("/verify", as: Reply.self, capability: .accountRead)
            XCTAssertEqual(fixture.requests.last?.value(forHTTPHeaderField: "Authorization"), "Bearer \(newToken)")
        }
    }

    func testCurrent401StillExpiresSessionAndClearsTokenAndAuthority() async throws {
        let started = expectation(description: "current session request sent")
        let fixture = AuthIsolationFixture(onDelayedStart: { started.fulfill() })
        let session = makeSession(fixture)
        defer { session.invalidateAndCancel(); AuthIsolationURLProtocol.remove(fixture) }
        let policy = EndpointRoutingPolicy()
        let client = APIClient(session: session, policy: policy)
        let keychain = FakeKeychain()
        let auth = AuthSession(api: IsolationLoginAPI(client: client), keychain: keychain)
        await auth.login(name: "alice", password: "test-password")
        let revision = auth.sessionRevision
        let request = Task { try await client.get("/delayed", as: Reply.self, capability: .accountRead) }
        defer { request.cancel() }
        await fulfillment(of: [started], timeout: 2)
        XCTAssertTrue(fixture.respond(status: 401))
        await expectUnauthorized(request)
        XCTAssertEqual(auth.state, .expired)
        XCTAssertNil(auth.user)
        XCTAssertFalse(keychain.hasToken)
        XCTAssertNil(policy.currentAuthority())
        XCTAssertGreaterThan(auth.sessionRevision, revision)
    }

    func testReconfigurationDuringTokenLookupCancelsBeforeSendingOldCredentials() async throws {
        let started = expectation(description: "old provider entered")
        let fixture = AuthIsolationFixture(onDelayedStart: {})
        let session = makeSession(fixture)
        defer { session.invalidateAndCancel(); AuthIsolationURLProtocol.remove(fixture) }
        let policy = EndpointRoutingPolicy()
        let client = APIClient(session: session, policy: policy)
        let gate = AuthIsolationTokenGate()
        defer { Task { await gate.release() } }
        client.configureAuth(tokenProvider: { started.fulfill(); return await gate.value() }, onUnauthorized: {},
                             authority: EndpointID.official.endpoint)
        let request = Task { try await client.get("/verify", as: Reply.self, capability: .accountRead) }
        defer { request.cancel() }
        await fulfillment(of: [started], timeout: 2)
        client.configureAuth(tokenProvider: { "new-token" }, onUnauthorized: {}, authority: EndpointID.mirror200.endpoint)
        await gate.release()
        do {
            _ = try await request.value
            XCTFail("旧 provider 完成后不得发送请求")
        } catch {
            XCTAssertTrue(error is CancellationError || (error as? URLError)?.code == .cancelled)
        }
        XCTAssertTrue(fixture.requests.isEmpty)
        XCTAssertEqual(policy.currentAuthority(), .mirror200)
    }

    func testRevokedTokenCannotReachAnotherEndpointWhileUnauthorizedCallbackIsSuspended() async throws {
        let started = expectation(description: "authenticated request sent")
        let callbackEntered = expectation(description: "unauthorized callback entered")
        callbackEntered.assertForOverFulfill = true
        let fixture = AuthIsolationFixture(onDelayedStart: { started.fulfill() })
        let session = makeSession(fixture)
        defer { session.invalidateAndCancel(); AuthIsolationURLProtocol.remove(fixture) }
        let policy = EndpointRoutingPolicy(initial: EndpointRoutingSnapshot(
            selectionMode: .manual(.mirror200), autoSelectedEndpointID: nil,
            usableEndpoints: [], validUntilByEndpoint: [:], measuredAt: nil))
        let client = APIClient(session: session, policy: policy)
        let gate = AuthIsolationTokenGate()
        defer { Task { await gate.release() } }
        client.configureAuth(tokenProvider: { "old-token" }, onUnauthorized: {
            callbackEntered.fulfill()
            _ = await gate.value()
        }, authority: EndpointID.official.endpoint)
        let first = Task { try await client.get("/delayed", as: Reply.self, capability: .accountRead) }
        defer { first.cancel() }
        await fulfillment(of: [started], timeout: 2)
        XCTAssertTrue(fixture.respond(status: 401))
        await fulfillment(of: [callbackEntered], timeout: 2)
        XCTAssertNil(policy.currentAuthority())

        do {
            _ = try await client.get("/verify", as: Reply.self, capability: .accountRead)
            XCTFail("注销回调未结束时，旧令牌也必须已被撤销")
        } catch AsmrAPIError.unauthorized {
        } catch {
            XCTFail("无令牌应在网络前明确拒绝：\(error)")
        }
        XCTAssertEqual(fixture.requests.count, 1, "不得把旧令牌发往公开选择的 mirror200")
        XCTAssertEqual(fixture.requests.first?.url?.host, EndpointID.official.endpoint.baseURL.host)
        await gate.release()
        await expectUnauthorized(first)
    }

    private func expectUnauthorized(_ task: Task<Reply, Error>) async {
        do {
            _ = try await task.value
            XCTFail("请求本身仍应报告 unauthorized")
        } catch AsmrAPIError.unauthorized {
        } catch {
            XCTFail("错误类型不符：\(error)")
        }
    }

    private func makeSession(_ fixture: AuthIsolationFixture) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AuthIsolationURLProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Auth-Isolation-Test": fixture.identifier]
        configuration.timeoutIntervalForResource = 5
        return URLSession(configuration: configuration)
    }
}

@MainActor
private final class IsolationLoginAPI: AuthSessionAPI {
    let client: APIClient
    var endpoint = EndpointID.official.endpoint
    private var loginCount = 0
    init(client: APIClient) { self.client = client }
    func loginWithEndpoint(name: String, password: String) async throws -> EndpointBoundResponse<LoginResponse> {
        loginCount += 1
        let user: [String: Any] = ["name": name, "loggedIn": true]
        let object: [String: Any] = ["token": "\(name)-\(loginCount)", "user": user]
        let data = try JSONSerialization.data(withJSONObject: object)
        return EndpointBoundResponse(value: try JSONDecoder().decode(LoginResponse.self, from: data), endpoint: endpoint)
    }
    func getCurrentUserWithEndpoint() async throws -> EndpointBoundResponse<AuthMeResponse> {
        throw AsmrAPIError.custom("Restore is outside this fixture")
    }
}

private actor AuthIsolationCounter {
    private(set) var count = 0
    func increment() { count += 1 }
}

private actor AuthIsolationTokenGate {
    private var continuation: CheckedContinuation<String?, Never>?
    private var released = false
    func value() async -> String? {
        if released { return "old-token" }
        return await withCheckedContinuation { continuation = $0 }
    }
    func release() {
        released = true
        continuation?.resume(returning: "old-token")
        continuation = nil
    }
}

private final class AuthIsolationFixture: @unchecked Sendable {
    let identifier = UUID().uuidString
    private let onDelayedStart: @Sendable () -> Void
    private let lock = NSLock()
    private var recorded: [URLRequest] = []
    private var pending: AuthIsolationURLProtocol?
    var requests: [URLRequest] { lock.lock(); defer { lock.unlock() }; return recorded }

    init(onDelayedStart: @escaping @Sendable () -> Void) {
        self.onDelayedStart = onDelayedStart
        AuthIsolationURLProtocol.register(self)
    }
    func started(_ request: AuthIsolationURLProtocol) {
        let delayed = request.request.url?.path == "/delayed"
        lock.lock()
        recorded.append(request.request)
        if delayed { pending = request }
        lock.unlock()
        if delayed { onDelayedStart() }
        else { request.deliver(status: 200, body: #"{"count":1}"#) }
    }
    func respond(status: Int, body: String = "") -> Bool {
        lock.lock(); let request = pending; pending = nil; lock.unlock()
        guard let request else { return false }
        request.deliver(status: status, body: body)
        return true
    }
    func cancelled(_ request: AuthIsolationURLProtocol) {
        lock.lock(); defer { lock.unlock() }
        if pending === request { pending = nil }
    }
}

private final class AuthIsolationURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private static var fixtures: [String: AuthIsolationFixture] = [:]
    private var fixture: AuthIsolationFixture?

    static func register(_ fixture: AuthIsolationFixture) {
        lock.lock(); defer { lock.unlock() }; fixtures[fixture.identifier] = fixture
    }
    static func remove(_ fixture: AuthIsolationFixture) {
        lock.lock(); defer { lock.unlock() }; fixtures.removeValue(forKey: fixture.identifier)
    }
    override class func canInit(with request: URLRequest) -> Bool { request.value(forHTTPHeaderField: "X-Auth-Isolation-Test") != nil }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock()
        let fixture = request.value(forHTTPHeaderField: "X-Auth-Isolation-Test").flatMap { Self.fixtures[$0] }
        Self.lock.unlock()
        guard let fixture else { client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable)); return }
        self.fixture = fixture
        fixture.started(self)
    }
    func deliver(status: Int, body: String) {
        guard let url = request.url, let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: [:]) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() { fixture?.cancelled(self) }
}
