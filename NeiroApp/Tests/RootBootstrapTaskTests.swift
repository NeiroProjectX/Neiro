import XCTest
@testable import Neiro

@MainActor
final class RootBootstrapTaskTests: XCTestCase {
    func testRepeatedAppearanceDoesNotRestoreAgainOrReloginAfterLogout() async throws {
        let fake = FakeAuthAPI(client: APIClient())
        let auth = AuthSession(api: fake, keychain: FakeKeychain(token: "saved-token"))
        let bootstrap = RootBootstrapTask()
        let first = bootstrap.start { await auth.restoreSession() }
        try await waitForRestore(fake)
        _ = bootstrap.start { await auth.restoreSession() }
        XCTAssertEqual(auth.sessionRevision, 1)

        XCTAssertTrue(fake.resumeRestore(.success(try restoredAccount())))
        await first.value
        await bootstrap.start { await auth.restoreSession() }.value
        XCTAssertEqual(auth.state, .authenticated)
        XCTAssertEqual(auth.sessionRevision, 1)
        XCTAssertEqual(fake.restoreResumeCount, 1)

        auth.logout()
        let logoutRevision = auth.sessionRevision
        await bootstrap.start { await auth.restoreSession() }.value
        XCTAssertEqual(auth.state, .loggedOut)
        XCTAssertEqual(auth.sessionRevision, logoutRevision)
        XCTAssertFalse(fake.hasPendingRestore)
    }

    func testCallerCancellationDoesNotCancelPendingStartup() async throws {
        let fake = FakeAuthAPI(client: APIClient())
        let auth = AuthSession(api: fake, keychain: FakeKeychain(token: "saved-token"))
        let bootstrap = RootBootstrapTask()
        let caller = Task {
            await bootstrap.start { await auth.restoreSession() }.value
        }
        try await waitForRestore(fake)
        caller.cancel()
        _ = bootstrap.start { await auth.restoreSession() }
        XCTAssertTrue(fake.resumeRestore(.success(try restoredAccount())))
        await caller.value

        XCTAssertEqual(auth.state, .authenticated)
        XCTAssertEqual(auth.sessionRevision, 1)
        XCTAssertEqual(fake.restoreResumeCount, 1)
    }

    func testRestoreFailureRemainsVisibleAndExplicitRetryStillWorks() async throws {
        let fake = FakeAuthAPI(client: APIClient())
        let auth = AuthSession(api: fake, keychain: FakeKeychain(token: "saved-token"))
        let bootstrap = RootBootstrapTask()
        let first = bootstrap.start { await auth.restoreSession() }
        try await waitForRestore(fake)
        XCTAssertTrue(fake.resumeRestore(.failure(AsmrAPIError.transport(URLError(.notConnectedToInternet)))))
        await first.value
        await bootstrap.start { await auth.restoreSession() }.value

        XCTAssertTrue(auth.isOffline)
        XCTAssertNotNil(auth.errorMessage)
        XCTAssertEqual(auth.sessionRevision, 1)
        XCTAssertFalse(fake.hasPendingRestore)

        let retry = Task { await auth.restoreSession() }
        try await waitForRestore(fake)
        XCTAssertTrue(fake.resumeRestore(.success(try restoredAccount())))
        await retry.value
        XCTAssertEqual(auth.state, .authenticated)
        XCTAssertEqual(auth.sessionRevision, 2)
        XCTAssertFalse(auth.isOffline)
    }

    private func restoredAccount() throws -> EndpointBoundResponse<AuthMeResponse> {
        let data = Data(#"{"auth":true,"user":{"name":"tester","loggedIn":true}}"#.utf8)
        return EndpointBoundResponse(value: try JSONDecoder().decode(AuthMeResponse.self, from: data),
                                     endpoint: EndpointID.official.endpoint)
    }

    private func waitForRestore(_ fake: FakeAuthAPI) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !fake.hasPendingRestore && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard fake.hasPendingRestore else {
            XCTFail("Authentication restore did not start")
            throw URLError(.timedOut)
        }
    }
}
