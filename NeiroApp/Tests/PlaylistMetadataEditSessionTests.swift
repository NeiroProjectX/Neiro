import SwiftUI
import UIKit
import XCTest
@testable import Neiro

@MainActor
final class PlaylistMetadataEditSessionTests: XCTestCase {
    private typealias Context = PlaylistMetadataEditSession.Context

    func testExpiredOrChangedAccountCannotSubmitAnOldDraft() async {
        for nextKey in [String?.none, "second"] {
            let editor = PlaylistMetadataEditSession()
            editor.appear(in: Context(accountKey: "first", panelID: 1))
            let changed = Context(accountKey: nextKey, panelID: 1)
            var requests = 0
            var completions = 0
            await editor.save(context: { changed }, mutation: {
                requests += 1
                return .saved
            }, didSave: { _ in completions += 1 })
            XCTAssertEqual(requests, 0)
            XCTAssertEqual(completions, 0)
            XCTAssertFalse(editor.canSave(in: changed))
            XCTAssertEqual(editor.errorMessage, editor.accountError(in: changed))
            XCTAssertNotNil(editor.errorMessage)
        }
    }

    func testAccountChangeBeforeScheduledTaskStartsDoesNotSendRequest() async {
        let editor = PlaylistMetadataEditSession()
        var context = Context(accountKey: "first", panelID: 1)
        editor.appear(in: context)
        var requests = 0
        let task = Task { @MainActor in
            await editor.save(context: { context }, mutation: {
                requests += 1
                return .saved
            }, didSave: { _ in XCTFail("Old draft must not close a panel") })
        }
        context = Context(accountKey: "second", panelID: 1)
        await task.value
        XCTAssertEqual(requests, 0)
        XCTAssertNotNil(editor.errorMessage)
    }

    func testDelayedSaveDoesNotDismissReplacementPanel() async throws {
        let panel = FloatingPanelCoordinator()
        panel.present(Text("Original"))
        let editor = PlaylistMetadataEditSession()
        let original = try XCTUnwrap(panel.currentPresentationID)
        editor.appear(in: Context(accountKey: "first", panelID: original))
        let started = expectation(description: "Save pending")
        let gate = PendingMetadataSave(started: started)
        let task = Task { @MainActor in
            await editor.save(context: { Context(accountKey: "first", panelID: panel.currentPresentationID) },
                              mutation: { await gate.run() }, didSave: { panel.dismiss(ifCurrent: $0) })
        }
        defer { task.cancel(); gate.finish(.failed("Test cleanup")) }
        await fulfillment(of: [started], timeout: 2)
        panel.present(Text("Replacement"))
        let replacement = panel.currentPresentationID
        _ = try XCTUnwrap(gate.finish(.saved) ? true : nil)
        await task.value
        XCTAssertTrue(panel.isPresented)
        XCTAssertEqual(panel.currentPresentationID, replacement)
        XCTAssertNotEqual(replacement, original)
        XCTAssertNil(editor.errorMessage)
    }

    func testAccountChangeDuringSaveShowsErrorAndDoesNotClosePanel() async throws {
        let editor = PlaylistMetadataEditSession()
        var context = Context(accountKey: "first", panelID: 1)
        editor.appear(in: context)
        let started = expectation(description: "Save pending")
        let gate = PendingMetadataSave(started: started)
        var completions = 0
        let task = Task { @MainActor in
            await editor.save(context: { context }, mutation: { await gate.run() },
                              didSave: { _ in completions += 1 })
        }
        defer { task.cancel(); gate.finish(.failed("Test cleanup")) }
        await fulfillment(of: [started], timeout: 2)
        context = Context(accountKey: "second", panelID: 1)
        _ = try XCTUnwrap(gate.finish(.saved) ? true : nil)
        await task.value
        XCTAssertEqual(completions, 0)
        XCTAssertEqual(editor.errorMessage, editor.accountError(in: context))
    }

    func testDuplicateSaveAndDetachedViewCannotDeliverExtraCompletion() async throws {
        let editor = PlaylistMetadataEditSession()
        let context = Context(accountKey: "first", panelID: 1)
        editor.appear(in: context)
        let started = expectation(description: "Only first save pending")
        let gate = PendingMetadataSave(started: started)
        var requests = 0
        var completions = 0
        let task = Task { @MainActor in
            await editor.save(context: { context }, mutation: {
                requests += 1
                return await gate.run()
            }, didSave: { _ in completions += 1 })
        }
        defer { task.cancel(); gate.finish(.failed("Test cleanup")) }
        await fulfillment(of: [started], timeout: 2)
        await editor.save(context: { context }, mutation: { requests += 1; return .saved },
                          didSave: { _ in completions += 1 })
        XCTAssertEqual(requests, 1)
        editor.disappear()
        _ = try XCTUnwrap(gate.finish(.saved) ? true : nil)
        await task.value
        XCTAssertEqual(completions, 0)
        XCTAssertFalse(editor.isSubmitting)
    }

    func testFailureStaysVisibleAndSuccessfulRetryClosesCurrentPanel() async {
        let editor = PlaylistMetadataEditSession()
        let context = Context(accountKey: "first", panelID: 7)
        editor.appear(in: context)
        await editor.save(context: { context }, mutation: { .failed("服务端拒绝保存") },
                          didSave: { _ in XCTFail("A failed save must keep the form open") })
        XCTAssertEqual(editor.errorMessage, "服务端拒绝保存")
        XCTAssertTrue(editor.canSave(in: context))
        var closedIDs: [Int] = []
        await editor.save(context: { context }, mutation: { .saved }, didSave: { closedIDs.append($0) })
        XCTAssertEqual(closedIDs, [7])
        XCTAssertNil(editor.errorMessage)
    }

    func testProductionEditEntryBuildsACompactFloatingFormWithExistingDraft() async throws {
        let client = APIClient(baseURL: EndpointID.official.endpoint.baseURL)
        let api = AsmrAPI(client: client)
        let auth = AuthSession(api: MetadataEditorAuthAPI(client: client), keychain: FakeKeychain())
        await auth.login(name: "owner", password: "test-password")
        XCTAssertEqual(auth.state, .authenticated)
        let membership = WorkPlaylistMembershipService(api: api, auth: auth)
        let playlists = PlaylistService(api: api, auth: auth, membership: membership)
        let panel = FloatingPanelCoordinator()
        let playlist = PlaylistSummary(id: "editable", name: "原来的名称", description: "保留说明", privacy: 1, userName: "owner")
        EditPlaylistMetadataView.present(playlist: playlist, accountKey: auth.authenticatedSessionKey, in: panel)
        let content = try XCTUnwrap(panel.content)
        let ready = expectation(description: "Floating form appeared")
        let root = UIHostingController(rootView: content
            .environment(auth).environment(playlists).environment(panel)
            .environment(\.horizontalSizeClass, .compact)
            .environment(\.verticalSizeClass, .regular)
            .environment(\.panelAvailableWidth, 320)
            .environment(\.panelVisibleHeight, 640)
            .onAppear { ready.fulfill() })
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 320, height: 640)
        window.rootViewController = root
        window.isHidden = false
        defer { panel.dismiss(); window.isHidden = true; window.rootViewController = nil }
        root.view.frame = window.bounds
        root.view.layoutIfNeeded()
        await fulfillment(of: [ready], timeout: 3)
        let fitted = root.sizeThatFits(in: CGSize(width: 320, height: 640))
        XCTAssertEqual(fitted.width, 288, accuracy: 1)
        XCTAssertGreaterThan(fitted.height, 200)
        XCTAssertLessThan(fitted.height, 600)
        XCTAssertNil(root.presentedViewController, "Edit must use the existing floating host, not a sheet")
        XCTAssertTrue(textFields(in: root.view).contains { $0.text == playlist.name })
        XCTAssertTrue(panel.isPresented)
        panel.dismissFromOutsideTap()
        XCTAssertFalse(panel.isPresented)
    }

    private func textFields(in view: UIView) -> [UITextField] {
        (view as? UITextField).map { [$0] } ?? view.subviews.flatMap { textFields(in: $0) }
    }
}

@MainActor
private final class PendingMetadataSave {
    let started: XCTestExpectation
    private var continuation: CheckedContinuation<PlaylistMetadataEditSession.Outcome, Never>?
    init(started: XCTestExpectation) { self.started = started }

    func run() async -> PlaylistMetadataEditSession.Outcome {
        guard !Task.isCancelled else { return .failed("Test task cancelled") }
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            started.fulfill()
        }
    }

    @discardableResult
    func finish(_ outcome: PlaylistMetadataEditSession.Outcome) -> Bool {
        guard let continuation else { return false }
        self.continuation = nil
        continuation.resume(returning: outcome)
        return true
    }
}

@MainActor
private final class MetadataEditorAuthAPI: AuthSessionAPI {
    let client: APIClient
    init(client: APIClient) { self.client = client }

    func loginWithEndpoint(name: String, password: String) async throws -> EndpointBoundResponse<LoginResponse> {
        let response = try JSONDecoder().decode(LoginResponse.self,
            from: Data(#"{"token":"test-token","user":{"name":"owner","loggedIn":true}}"#.utf8))
        return EndpointBoundResponse(value: response, endpoint: EndpointID.official.endpoint)
    }

    func getCurrentUserWithEndpoint() async throws -> EndpointBoundResponse<AuthMeResponse> {
        throw URLError(.unsupportedURL)
    }
}
