import XCTest
import Security
@testable import Neiro

// MARK: - authority 生命周期测试
// 验证 AuthSession 的 authority 提交、凭据失败清理和注销后迟到响应隔离。

// MARK: - 可控 Fake 认证 API（continuation 不响应 Task 取消）

/// 用手工恢复的 continuation 模拟注销后迟到成功；故意不响应 Task 取消。
/// 所有等待有界，continuation 只恢复一次。
@MainActor
final class FakeAuthAPI: AuthSessionAPI {
    let client: APIClient
    private var loginCont: CheckedContinuation<EndpointBoundResponse<LoginResponse>, Error>?
    private var restoreCont: CheckedContinuation<EndpointBoundResponse<AuthMeResponse>, Error>?
    private(set) var loginResumeCount = 0
    private(set) var restoreResumeCount = 0

    init(client: APIClient) { self.client = client }

    var hasPendingLogin: Bool { loginCont != nil }
    var hasPendingRestore: Bool { restoreCont != nil }

    func loginWithEndpoint(name: String, password: String) async throws -> EndpointBoundResponse<LoginResponse> {
        try await withCheckedThrowingContinuation { self.loginCont = $0 }
    }
    func getCurrentUserWithEndpoint() async throws -> EndpointBoundResponse<AuthMeResponse> {
        try await withCheckedThrowingContinuation { self.restoreCont = $0 }
    }

    @discardableResult
    func resumeLogin(_ result: Result<EndpointBoundResponse<LoginResponse>, Error>) -> Bool {
        guard let c = loginCont else { return false }
        loginCont = nil
        loginResumeCount += 1
        switch result {
        case .success(let v): c.resume(returning: v)
        case .failure(let e): c.resume(throwing: e)
        }
        return true
    }
    @discardableResult
    func resumeRestore(_ result: Result<EndpointBoundResponse<AuthMeResponse>, Error>) -> Bool {
        guard let c = restoreCont else { return false }
        restoreCont = nil
        restoreResumeCount += 1
        switch result {
        case .success(let v): c.resume(returning: v)
        case .failure(let e): c.resume(throwing: e)
        }
        return true
    }
}

// MARK: - 完成结果盒（有界等待任务终止）

/// NSLock 保护的结果盒，用于有界等待 login/restore Task 在迟到 resume 后终止（不挂起）。
private final class LifeCycleResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _completed = false
    func markCompleted() { lock.lock(); _completed = true; lock.unlock() }
    var didComplete: Bool { lock.lock(); defer { lock.unlock() }; return _completed }
}

/// awaitPending 超时错误：pending continuation 未在尝试上限内建立，
/// 测试立即失败停止，避免后续 logout/resume no-op 与悬挂 Task。
private enum TestError: Error { case pendingTimeout }

// MARK: - 测试

@MainActor
final class AuthAuthorityLifecycleTests: XCTestCase {
    private let officialHost = "api.asmr.one"
    private let mirror200Host = "api.asmr-200.com"
    private var token: String!

    override func setUp() {
        super.setUp()
        token = UUID().uuidString
    }

    override func tearDown() {
        XCTAssertTrue(APIClientRoutingMockURLProtocol.assertNoActive(token: token),
                      "tearDown 时仍有活跃请求")
        APIClientRoutingMockURLProtocol.clear(token: token)
        super.tearDown()
    }

    // MARK: - 辅助

    private func json(_ s: String) -> Data { Data(s.utf8) }

    private func validLoginResponse() -> Data {
        json(#"{"token":"abc","user":{"name":"tester","loggedIn":true}}"#)
    }
    private func invalidLoginResponse() -> Data {
        json(#"{"token":"abc","user":{"name":"","loggedIn":false}}"#)
    }
    private func validAuthMeResponse() -> Data {
        json(#"{"auth":true,"user":{"name":"tester","loggedIn":true}}"#)
    }
    private func invalidAuthMeResponse() -> Data {
        json(#"{"auth":false,"user":{"name":"","loggedIn":false}}"#)
    }

    /// 固定时钟 policy：auto 模式，autoSelected + usable 均未过期（validFor 600s）。
    private func makePolicy(autoSelected: EndpointID, usable: [EndpointID], now: Date = Date()) -> EndpointRoutingPolicy {
        let validUntil = now.addingTimeInterval(600)
        var ids = usable
        if !ids.contains(autoSelected) { ids.append(autoSelected) }
        let validUntilByEndpoint = Dictionary(uniqueKeysWithValues: ids.map { ($0, validUntil) })
        let snap = EndpointRoutingSnapshot(selectionMode: .auto,
                                           autoSelectedEndpointID: autoSelected,
                                           usableEndpoints: usable,
                                           validUntilByEndpoint: validUntilByEndpoint,
                                           measuredAt: now)
        return EndpointRoutingPolicy(initial: snap, clock: { now })
    }

    private func makeClient(policy: EndpointRoutingPolicy) -> APIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [APIClientRoutingMockURLProtocol.self]
        config.httpAdditionalHeaders = ["X-Test-Token": token]
        let session = URLSession(configuration: config)
        return APIClient(session: session, policy: policy)
    }

    /// URLProtocol 路径用真实 AsmrAPI（经 mock 拦截）。
    private func makeSession(policy: EndpointRoutingPolicy, keychain: AuthKeychain = FakeKeychain()) -> AuthSession {
        let client = makeClient(policy: policy)
        let api = AsmrAPI(client: client)
        return AuthSession(api: api, keychain: keychain)
    }

    /// 迟到成功测试用可控 FakeAuthAPI（不经 URLProtocol，continuation 不响应取消）。
    private func makeSessionWithFake(policy: EndpointRoutingPolicy, keychain: AuthKeychain = FakeKeychain()) -> (AuthSession, FakeAuthAPI) {
        let client = makeClient(policy: policy)
        let api = FakeAuthAPI(client: client)
        let session = AuthSession(api: api, keychain: keychain)
        return (session, api)
    }

    /// 经 JSONDecoder 构造有效登录回执。
    private func makeLoginBound(endpoint: APIEndpoint = EndpointID.mirror200.endpoint,
                                token: String = "abc", name: String = "tester") throws -> EndpointBoundResponse<LoginResponse> {
        let body = json(#"{"token":"\#(token)","user":{"name":"\#(name)","loggedIn":true}}"#)
        let resp = try JSONDecoder().decode(LoginResponse.self, from: body)
        return EndpointBoundResponse(value: resp, endpoint: endpoint)
    }
    private func makeAuthMeBound(endpoint: APIEndpoint = EndpointID.mirror200.endpoint,
                                 name: String = "tester") throws -> EndpointBoundResponse<AuthMeResponse> {
        let body = json(#"{"auth":true,"user":{"name":"\#(name)","loggedIn":true}}"#)
        let resp = try JSONDecoder().decode(AuthMeResponse.self, from: body)
        return EndpointBoundResponse(value: resp, endpoint: endpoint)
    }

    /// 有界等待 continuation 建立；超时抛错，避免后续恢复 no-op 或任务悬挂。
    private func awaitPending(pending: () -> Bool) async throws {
        var attempts = 0
        while !pending() && attempts < 200 {
            await Task.yield()
            attempts += 1
        }
        guard pending() else { throw TestError.pendingTimeout }
    }

    // MARK: - login lifecycle

    /// login 成功 + Keychain 成功 → 提交实际尝试端点为 authority。
    func testLoginSuccessBindsAuthority() async {
        let policy = makePolicy(autoSelected: .mirror200, usable: [.official, .mirror200])
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 200, body: validLoginResponse()), forHost: mirror200Host, token: token)
        let keychain = FakeKeychain()
        let session = makeSession(policy: policy, keychain: keychain)

        await session.login(name: "tester", password: "pw")

        XCTAssertEqual(session.state, .authenticated, "登录成功")
        XCTAssertEqual(policy.currentAuthority(), .mirror200, "三重验收通过后提交 authority")
        XCTAssertTrue(keychain.hasToken, "Keychain 已保存")
    }

    /// LoginResponse 无效（loggedIn=false / name 空）→ 不 bind、不保存 Keychain。
    func testLoginResponseInvalidDoesNotBind() async {
        let policy = makePolicy(autoSelected: .mirror200, usable: [.official, .mirror200])
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 200, body: invalidLoginResponse()), forHost: mirror200Host, token: token)
        let keychain = FakeKeychain()
        let session = makeSession(policy: policy, keychain: keychain)

        await session.login(name: "tester", password: "pw")

        XCTAssertEqual(session.state, .loggedOut, "无效响应不进入 authenticated")
        XCTAssertNil(policy.currentAuthority(), "无效响应不 bind")
        XCTAssertFalse(keychain.hasToken, "无效响应不保存 Keychain")
    }

    /// Keychain 保存失败 → 不 bind、不进入 authenticated。
    func testKeychainSaveFailureDoesNotBind() async {
        let policy = makePolicy(autoSelected: .mirror200, usable: [.official, .mirror200])
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 200, body: validLoginResponse()), forHost: mirror200Host, token: token)
        let keychain = FakeKeychain()
        keychain.saveShouldFail = true
        let session = makeSession(policy: policy, keychain: keychain)

        await session.login(name: "tester", password: "pw")

        XCTAssertEqual(session.state, .loggedOut, "Keychain 保存失败不进入 authenticated")
        XCTAssertNil(policy.currentAuthority(), "Keychain 失败不 bind")
    }

    /// login 进行中 logout，随后迟到 login **成功**响应经 stale generation guard 不 bind。
    /// 用可控 FakeAuthAPI（continuation 不响应 Task 取消）：启动 login → 确认挂起 → logout 使
    /// generation 失效并清 authority → 手工 resume 成功 EndpointBoundResponse。断言不 bind、
    /// 不保存 Keychain、状态保持 loggedOut、continuation 恰好一次 resume、任务有界结束。
    func testLoginStaleAfterLogoutDoesNotBind() async throws {
        let policy = makePolicy(autoSelected: .mirror200, usable: [.official, .mirror200])
        policy.bindAuthority(.official)  // 预置旧 authority，验证迟到成功不覆盖
        let keychain = FakeKeychain()
        let (session, fake) = makeSessionWithFake(policy: policy, keychain: keychain)

        let box = LifeCycleResultBox()
        let loginTask = Task { @MainActor in
            await session.login(name: "tester", password: "pw")
            box.markCompleted()
        }

        // 等待 login 挂起在 fake continuation（不响应取消，仅手工 resume）
        try await awaitPending(pending: { fake.hasPendingLogin })
        XCTAssertTrue(fake.hasPendingLogin, "login 应挂起在 fake continuation")

        // 中途 logout：使 loginGeneration 失效并清 authority
        session.logout()
        XCTAssertEqual(session.state, .loggedOut, "logout")
        XCTAssertNil(policy.currentAuthority(), "logout 清除旧 authority")

        // 手工 resume 成功响应（真实迟到成功，非取消）
        let bound = try makeLoginBound(endpoint: EndpointID.mirror200.endpoint)
        XCTAssertTrue(fake.resumeLogin(.success(bound)), "resume 应命中 continuation")

        // 有界等待 login 任务结束
        let exp = expectation(description: "login task completed after late resume")
        let watcher = Task { _ = await loginTask.value; exp.fulfill() }
        await fulfillment(of: [exp], timeout: 5)
        watcher.cancel()

        XCTAssertTrue(box.didComplete, "login 任务应在迟到 resume 后结束（不挂起）")
        XCTAssertEqual(session.state, .loggedOut, "stale generation login 不进入 authenticated")
        XCTAssertNil(policy.currentAuthority(), "stale generation login 不 bind、不覆盖 logout 清除")
        XCTAssertFalse(keychain.hasToken, "stale generation login 不保存 Keychain")
        XCTAssertEqual(fake.loginResumeCount, 1, "continuation 恰好一次 resume")
        XCTAssertFalse(fake.hasPendingLogin, "无悬挂 continuation")
    }

    /// 旧 authority 存在时，失败 login（401 凭据错误）不覆盖旧 authority。
    func testOldAuthorityNotOverwrittenByFailedLogin() async {
        let policy = makePolicy(autoSelected: .mirror200, usable: [.official, .mirror200])
        policy.bindAuthority(.official)  // 旧 authority
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 401, body: Data()), forHost: mirror200Host, token: token)
        let keychain = FakeKeychain()
        let session = makeSession(policy: policy, keychain: keychain)

        await session.login(name: "tester", password: "wrong")

        XCTAssertEqual(session.state, .loggedOut, "登录失败")
        XCTAssertEqual(policy.currentAuthority(), .official, "失败登录不覆盖旧 authority")
    }

    // MARK: - restore lifecycle

    /// restore 成功（token 已保存 + 响应有效）→ 提交实际端点为 authority。
    func testRestoreSuccessBindsAuthority() async {
        let policy = makePolicy(autoSelected: .mirror200, usable: [.official, .mirror200])
        let keychain = FakeKeychain(token: "saved-token")
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 200, body: validAuthMeResponse()), forHost: mirror200Host, token: token)
        let session = makeSession(policy: policy, keychain: keychain)

        await session.restoreSession()

        XCTAssertEqual(session.state, .authenticated, "恢复成功")
        XCTAssertEqual(policy.currentAuthority(), .mirror200, "恢复验收通过后提交 authority")
    }

    /// restore 网络失败 → 保留 token 与原 authority，离线 restoring（唯一保留分支）。
    func testRestoreNetworkFailurePreservesAuthority() async {
        let policy = makePolicy(autoSelected: .mirror200, usable: [.official, .mirror200])
        policy.bindAuthority(.mirror200)  // 旧 authority
        let keychain = FakeKeychain(token: "saved-token")
        // 无响应配置 → URLError.cannotFindHost → transport 错误
        let session = makeSession(policy: policy, keychain: keychain)

        await session.restoreSession()

        XCTAssertEqual(session.state, .restoring, "网络失败保持 restoring")
        XCTAssertTrue(session.isOffline, "网络失败离线")
        XCTAssertEqual(policy.currentAuthority(), .mirror200, "网络失败保留旧 authority")
        XCTAssertTrue(keychain.hasToken, "网络失败保留 token")
    }

    /// 设备锁定等暂态不可读：凭据必须保留，且恢复任务结束后不得继续禁用交互。
    func testRestoreKeepsSessionWhenKeychainTemporarilyUnavailable() async {
        let policy = makePolicy(autoSelected: .mirror200, usable: [.official, .mirror200])
        let keychain = FakeKeychain(token: "saved-token")
        keychain.readShouldFail = true
        keychain.readFailure = .status(errSecInteractionNotAllowed)
        let session = makeSession(policy: policy, keychain: keychain)

        await session.restoreSession()

        XCTAssertEqual(session.state, .restoring, "暂不可读保持待验证状态")
        XCTAssertTrue(session.isOffline, "暂不可读标记离线")
        XCTAssertTrue(keychain.hasToken, "暂不可读不得删除凭据")
        XCTAssertFalse(session.isVerifyingAccount, "恢复任务已结束，交互门禁不得继续禁用")
    }

    /// restore 401 → 清 authority、删 Keychain、expired。
    func testRestore401ClearsAuthority() async {
        let policy = makePolicy(autoSelected: .mirror200, usable: [.official, .mirror200])
        policy.bindAuthority(.mirror200)  // 旧 authority
        let keychain = FakeKeychain(token: "saved-token")
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 401, body: Data()), forHost: mirror200Host, token: token)
        let session = makeSession(policy: policy, keychain: keychain)

        await session.restoreSession()

        XCTAssertEqual(session.state, .expired, "401 → expired")
        XCTAssertNil(policy.currentAuthority(), "401 清除 authority")
        XCTAssertFalse(keychain.hasToken, "401 删除 Keychain")
    }

    /// restore 响应无效（auth=false）→ 清 authority、删 Keychain、expired。
    func testRestoreInvalidClearsAuthority() async {
        let policy = makePolicy(autoSelected: .mirror200, usable: [.official, .mirror200])
        policy.bindAuthority(.mirror200)  // 旧 authority
        let keychain = FakeKeychain(token: "saved-token")
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 200, body: invalidAuthMeResponse()), forHost: mirror200Host, token: token)
        let session = makeSession(policy: policy, keychain: keychain)

        await session.restoreSession()

        XCTAssertEqual(session.state, .expired, "invalid → expired")
        XCTAssertNil(policy.currentAuthority(), "invalid 清除 authority")
        XCTAssertFalse(keychain.hasToken, "invalid 删除 Keychain")
    }

    /// restore 前重新注入 token provider：预置 Keychain token → 先 clearAuth 清 provider →
    /// restore；URLProtocol 记录 `Authorization: Bearer saved-token`，恢复成功并 bind。
    /// 验证 clearAuth 后 restore 仍携带 Bearer（wireAuthHandlers 在 restore 前重新注入），
    /// 否则 getCurrentUser 不带 Bearer 会被服务端 401（mock 这里以 header 区分）。
    func testRestoreReinjectsTokenProviderAfterClearAuth() async {
        let policy = makePolicy(autoSelected: .mirror200, usable: [.official, .mirror200])
        let keychain = FakeKeychain(token: "saved-token")
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 200, body: validAuthMeResponse()), forHost: mirror200Host, token: token)
        let client = makeClient(policy: policy)
        let api = AsmrAPI(client: client)
        let session = AuthSession(api: api, keychain: keychain)

        // 显式清 token provider（模拟 logout 删除失败后 provider 被清空）
        client.clearAuth()

        await session.restoreSession()

        XCTAssertEqual(session.state, .authenticated, "恢复成功")
        XCTAssertEqual(policy.currentAuthority(), .mirror200, "恢复验收通过后 bind authority")
        let log = APIClientRoutingMockURLProtocol.requestLog(token: token)
        XCTAssertEqual(log.count, 1, "restore 发起一次请求")
        XCTAssertEqual(log.first?.authorization, "Bearer saved-token", "restore 前重新注入 provider，请求携带 Bearer")
    }

    /// restore 进行中 logout，随后迟到 restore **成功**响应经 stale generation guard 不 bind。
    func testRestoreStaleAfterLogoutDoesNotBind() async throws {
        let policy = makePolicy(autoSelected: .mirror200, usable: [.official, .mirror200])
        policy.bindAuthority(.official)  // 预置旧 authority
        let keychain = FakeKeychain(token: "saved-token")
        let (session, fake) = makeSessionWithFake(policy: policy, keychain: keychain)

        let box = LifeCycleResultBox()
        let restoreTask = Task { @MainActor in
            await session.restoreSession()
            box.markCompleted()
        }

        try await awaitPending(pending: { fake.hasPendingRestore })
        XCTAssertTrue(fake.hasPendingRestore, "restore 应挂起在 fake continuation")

        session.logout()
        XCTAssertEqual(session.state, .loggedOut, "logout")
        XCTAssertNil(policy.currentAuthority(), "logout 清除旧 authority")

        let bound = try makeAuthMeBound(endpoint: EndpointID.mirror200.endpoint)
        XCTAssertTrue(fake.resumeRestore(.success(bound)), "resume 应命中 continuation")

        let exp = expectation(description: "restore task completed after late resume")
        let watcher = Task { _ = await restoreTask.value; exp.fulfill() }
        await fulfillment(of: [exp], timeout: 5)
        watcher.cancel()

        XCTAssertTrue(box.didComplete, "restore 任务应在迟到 resume 后结束（不挂起）")
        XCTAssertEqual(session.state, .loggedOut, "stale restore 不进入 authenticated")
        XCTAssertNil(policy.currentAuthority(), "stale restore 不 bind、不覆盖 logout 清除")
        XCTAssertEqual(fake.restoreResumeCount, 1, "continuation 恰好一次 resume")
        XCTAssertFalse(fake.hasPendingRestore, "无悬挂 continuation")
    }

    // MARK: - restore 无凭据/读取失败/空 token 清 authority

    /// restore 无凭据（Keychain missing）→ 清残留 authority、loggedOut。
    func testRestoreMissingClearsAuthority() async {
        let policy = makePolicy(autoSelected: .mirror200, usable: [.official, .mirror200])
        policy.bindAuthority(.official)  // 预置残留 authority
        let keychain = FakeKeychain(token: nil)  // 无 token → readToken 抛 missing
        let session = makeSession(policy: policy, keychain: keychain)

        await session.restoreSession()

        XCTAssertEqual(session.state, .loggedOut, "无凭据 → loggedOut")
        XCTAssertNil(policy.currentAuthority(), "无凭据清残留 authority")
    }

    /// restore Keychain 读取失败（非 missing）→ 清残留 authority、loggedOut + 提示。
    func testRestoreReadErrorClearsAuthority() async {
        let policy = makePolicy(autoSelected: .mirror200, usable: [.official, .mirror200])
        policy.bindAuthority(.official)
        let keychain = FakeKeychain(token: "stale")
        keychain.readShouldFail = true  // readToken 抛 unexpectedData
        let session = makeSession(policy: policy, keychain: keychain)

        await session.restoreSession()

        XCTAssertEqual(session.state, .loggedOut, "读取失败 → loggedOut")
        XCTAssertNil(policy.currentAuthority(), "读取失败清残留 authority")
        XCTAssertNotNil(session.errorMessage, "读取失败暴露提示")
    }

    /// restore 空 token（readToken 返回 ""）→ 清残留 authority、loggedOut。
    func testRestoreEmptyTokenClearsAuthority() async {
        let policy = makePolicy(autoSelected: .mirror200, usable: [.official, .mirror200])
        policy.bindAuthority(.official)
        let keychain = FakeKeychain(token: "")  // 空字符串，非 nil 非 missing
        let session = makeSession(policy: policy, keychain: keychain)

        await session.restoreSession()

        XCTAssertEqual(session.state, .loggedOut, "空 token → loggedOut")
        XCTAssertNil(policy.currentAuthority(), "空 token 清残留 authority")
    }

    // MARK: - logout lifecycle

    /// logout 清 authority，即使 Keychain 删除失败也清内存 authority。
    func testLogoutClearsAuthorityEvenIfKeychainDeleteFails() {
        let policy = makePolicy(autoSelected: .mirror200, usable: [.official, .mirror200])
        policy.bindAuthority(.mirror200)
        let keychain = FakeKeychain()
        keychain.deleteShouldFail = true
        let session = makeSession(policy: policy, keychain: keychain)

        session.logout()

        XCTAssertEqual(session.state, .loggedOut, "logout")
        XCTAssertNil(policy.currentAuthority(), "即使 Keychain 删除失败也清内存 authority")
        XCTAssertNotNil(session.errorMessage, "Keychain 删除失败暴露 errorMessage")
    }
}
