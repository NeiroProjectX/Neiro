import Foundation
import UIKit
import XCTest
@testable import Neiro

@MainActor
final class PlaylistRestorationTests: XCTestCase {
    func testMarkedPlaylistKeepsServerIdentityAndSystemPermissions() throws {
        let marked = try JSONDecoder().decode(PlaylistSummary.self, from: Data(
            #"{"id":"account-specific-uuid","name":"__SYS_PLAYLIST_MARKED","user_name":"owner"}"#.utf8))
        XCTAssertEqual(marked.id, "account-specific-uuid")
        XCTAssertEqual(marked.displayName, "我的标记")
        XCTAssertTrue(marked.canManageWorks(by: "owner"))
        XCTAssertFalse(marked.canManageWorks(by: "other"))
        XCTAssertFalse(marked.canEditMetadata(by: "owner"))
        XCTAssertFalse(marked.canDelete(by: "owner"))
        for name in ["__SYS_PLAYLIST_LIKED", "__SYS_PLAYLIST_UNKNOWN"] {
            let system = PlaylistSummary(id: "system", name: name, userName: "owner")
            XCTAssertFalse(system.canManageWorks(by: "owner"))
            XCTAssertFalse(system.canDelete(by: "owner"))
        }
    }

    func testEmptyPlaylistIconUsesHighResolutionAppArtwork() throws {
        let image = try XCTUnwrap(UIImage(named: "NeiroLogo"))
        let pixels = try XCTUnwrap(image.cgImage)
        XCTAssertGreaterThanOrEqual(pixels.width, 1024)
        XCTAssertGreaterThanOrEqual(pixels.height, 1024)
    }

    func testBatchAddUsesOneMutationAndUpdatesSystemMembershipAndCover() async throws {
        let token = UUID().uuidString
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [APIClientRoutingMockURLProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Test-Token": token]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel(); APIClientRoutingMockURLProtocol.clear(token: token) }
        let client = APIClient(session: session)
        let api = AsmrAPI(client: client)
        let auth = AuthSession(api: PlaylistRestorationAuthAPI(client: client), keychain: FakeKeychain())
        await auth.login(name: "owner", password: "test")
        let membership = WorkPlaylistMembershipService(api: api, auth: auth)
        let playlists = PlaylistService(api: api, auth: auth, membership: membership)
        await membership.ensureSynced()
        await playlists.ensureSynced()
        let host = APIClient.defaultBaseURL.host!
        APIClientRoutingMockURLProtocol.setResponse(.init(body: Data(
            #"{"playlists":[{"id":"marked","name":"__SYS_PLAYLIST_MARKED","user_name":"owner","works_count":0}],"pagination":{"page":1,"pageSize":20,"totalCount":1}}"#.utf8)),
            forHost: host, token: token)
        await playlists.loadList(filter: .owned, page: 1, pageSize: 20)
        APIClientRoutingMockURLProtocol.setResponse(.init(body: Data(
            #"{"id":"marked","name":"__SYS_PLAYLIST_MARKED","user_name":"owner","works_count":2,"latestWorkID":102,"works":[{"id":101,"title":"First"},{"id":102,"title":"Second"}],"pagination":{"page":1,"pageSize":100,"totalCount":2}}"#.utf8)),
            forHost: host, token: token)
        let success = await playlists.addWorks(playlistID: "marked", workIDs: [101, 102, 101])
        XCTAssertTrue(success)
        let mutations = APIClientRoutingMockURLProtocol.requestLog(token: token).filter {
            $0.path == "/api/playlist/add-works-to-playlist"
        }
        XCTAssertEqual(mutations.count, 1)
        for id in [101, 102] {
            XCTAssertEqual(membership.isInPlaylist(workID: id, playlistID: "marked"), true)
            XCTAssertEqual(membership.nonSystemMembershipCount(workID: id), 0)
        }
        let updated = try XCTUnwrap(playlists.partition(for: .owned).playlists.first)
        XCTAssertEqual(updated.latestWorkID, 102)
        XCTAssertEqual(updated.worksCount, 2)

        APIClientRoutingMockURLProtocol.setResponse(.init(body: Data(
            #"{"id":"marked","name":"__SYS_PLAYLIST_MARKED","user_name":"owner","works_count":3,"latestWorkID":103,"works":[{"id":103,"title":"Only confirmed work"}],"pagination":{"page":1,"pageSize":100,"totalCount":1}}"#.utf8)),
            forHost: host, token: token)
        let partial = await playlists.addWorks(playlistID: "marked", workIDs: [103, 104])
        XCTAssertFalse(partial, "A 2xx response must not turn missing server membership into success")
        XCTAssertEqual(membership.isInPlaylist(workID: 103, playlistID: "marked"), true)
        XCTAssertNotEqual(membership.isInPlaylist(workID: 104, playlistID: "marked"), true)

        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 403), forHost: host, token: token)
        let failed = await playlists.addWorks(playlistID: "marked", workIDs: [105, 106])
        XCTAssertFalse(failed)
        XCTAssertNotEqual(membership.isInPlaylist(workID: 105, playlistID: "marked"), true)
        XCTAssertNotEqual(membership.isInPlaylist(workID: 106, playlistID: "marked"), true)
        XCTAssertNotNil(playlists.errors["marked|105|add"])
    }
}

@MainActor
private final class PlaylistRestorationAuthAPI: AuthSessionAPI {
    let client: APIClient
    init(client: APIClient) { self.client = client }

    func loginWithEndpoint(name: String, password: String) async throws -> EndpointBoundResponse<LoginResponse> {
        let response = try JSONDecoder().decode(LoginResponse.self, from: Data(
            #"{"token":"test-token","user":{"name":"owner","loggedIn":true}}"#.utf8))
        return EndpointBoundResponse(value: response, endpoint: EndpointID.official.endpoint)
    }

    func getCurrentUserWithEndpoint() async throws -> EndpointBoundResponse<AuthMeResponse> {
        throw URLError(.unsupportedURL)
    }
}
