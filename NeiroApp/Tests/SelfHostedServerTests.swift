import XCTest
@testable import Neiro

@MainActor
final class SelfHostedServerTests: XCTestCase {

    private func makeDefaults(_ suffix: String) -> (UserDefaults, String) {
        let suite = "com.neiro.tests.selfhosted.\(suffix).\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    override func tearDown() {
        MockSelfHostedURLProtocol.handler = nil
        super.tearDown()
    }

    func testStoreDefaultsToDisabledAndOfficialCluster() {
        let (defaults, suite) = makeDefaults("defaults")
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = SelfHostedServerStore(defaults: defaults, keychain: FakeKeychain())
        XCTAssertFalse(store.isEnabled)
        XCTAssertTrue(store.servers.isEmpty)
        XCTAssertNil(store.activeServerID)
        XCTAssertNil(store.activeServer)
        XCTAssertFalse(store.isSelfHostedActive)
        XCTAssertFalse(store.hasConfiguredServers)
        XCTAssertEqual(store.activeImageRequestContext, .asmrOne)
    }

    func testEnablingAddingActivatingAndDisablingRevertsCleanly() {
        let (defaults, suite) = makeDefaults("lifecycle")
        defer { defaults.removePersistentDomain(forName: suite) }

        let keychain = FakeKeychain()
        let policy = EndpointRoutingPolicy()
        let store = SelfHostedServerStore(defaults: defaults, keychain: keychain)
        store.attachRoutingPolicy(policy)

        let profile = SelfHostedServerProfile(
            name: "家里 NAS",
            baseURLString: "http://192.168.1.10:8888",
            username: "admin",
            requiresAuth: true
        )
        store.setEnabled(true)
        store.upsertServer(
            profile,
            token: "jwt-nas-token",
            cookie: "cf_clearance=abc",
            activateImmediately: true
        )

        XCTAssertTrue(store.isEnabled)
        XCTAssertTrue(store.hasConfiguredServers)
        XCTAssertTrue(store.isSelfHostedActive)
        XCTAssertEqual(store.activeServer?.id, profile.id)
        XCTAssertEqual(policy.resolveCurrentBaseURL(), URL(string: "http://192.168.1.10:8888"))
        XCTAssertEqual(
            policy.resolveCandidates(for: .publicMetadataRead),
            [APIEndpoint(baseURL: URL(string: "http://192.168.1.10:8888")!, displayName: "家里 NAS", kind: .selfHosted)]
        )
        XCTAssertEqual(store.activeImageRequestContext.userAgent, "Neiro")
        XCTAssertNil(store.activeImageRequestContext.referer)
        XCTAssertEqual(
            store.activeImageRequestContext.additionalHeaders,
            ["Authorization": "Bearer jwt-nas-token", "Cookie": "cf_clearance=abc"]
        )

        // 关闭总开关时自动切回官方集群且不破坏已保存服务器。
        store.setEnabled(false)
        XCTAssertFalse(store.isSelfHostedActive)
        XCTAssertNil(store.activeServer)
        XCTAssertNil(policy.currentSelfHostedOverride())
        XCTAssertEqual(policy.resolveCandidates(for: .publicMetadataRead), EndpointID.allEndpoints)
        XCTAssertEqual(store.servers.count, 1)

        // 删除后 Keychain 与列表同步清理。
        store.setEnabled(true)
        store.removeServer(id: profile.id)
        XCTAssertTrue(store.servers.isEmpty)
        XCTAssertNil(store.readToken(forServerID: profile.id))
        XCTAssertNil(store.readCookie(forServerID: profile.id))
    }

    func testURLNormalizationAndPlainHTTPDetection() {
        XCTAssertEqual(
            SelfHostedServerStore.normalizeServerURL("192.168.1.25:8888/"),
            URL(string: "http://192.168.1.25:8888")
        )
        XCTAssertEqual(
            SelfHostedServerStore.normalizeServerURL("nas.local:8888"),
            URL(string: "http://nas.local:8888")
        )
        XCTAssertEqual(
            SelfHostedServerStore.normalizeServerURL("kiko.example.com/"),
            URL(string: "https://kiko.example.com")
        )
        XCTAssertNil(SelfHostedServerStore.normalizeServerURL("ftp://example.com"))
        XCTAssertNil(SelfHostedServerStore.normalizeServerURL("   "))

        XCTAssertFalse(SelfHostedServerStore.isPlainHTTPNonLocal(URL(string: "http://192.168.1.10:8888")!))
        XCTAssertFalse(SelfHostedServerStore.isPlainHTTPNonLocal(URL(string: "https://kiko.example.com")!))
        XCTAssertTrue(SelfHostedServerStore.isPlainHTTPNonLocal(URL(string: "http://kiko.example.com")!))
    }

    func testProbeDetectsNoAuthAndAuthRequired() async {
        let (defaults, suite) = makeDefaults("probe")
        defer { defaults.removePersistentDomain(forName: suite) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockSelfHostedURLProtocol.self]
        let session = URLSession(configuration: config)
        let store = SelfHostedServerStore(defaults: defaults, keychain: FakeKeychain(), session: session)
        let url = URL(string: "http://192.168.1.10:8888")!

        // 1. 免密模式（/api/auth/me 返回 auth: false）
        MockSelfHostedURLProtocol.handler = { request in
            let responseURL = request.url!
            if responseURL.path == "/api/health" {
                let resp = HTTPURLResponse(url: responseURL, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (resp, Data("OK".utf8))
            }
            let json = #"{"auth":false,"user":{"name":"admin","group":"administrator","loggedIn":true}}"#
            let resp = HTTPURLResponse(url: responseURL, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, Data(json.utf8))
        }
        let noAuthSnap = await store.probeServer(baseURL: url, cookie: nil, bearerToken: nil)
        XCTAssertTrue(noAuthSnap.isReachable)
        XCTAssertEqual(noAuthSnap.requiresAuth, false)

        // 2. 开启登录保护且缺 /api/health（/api/health 404，/api/auth/me 401）
        MockSelfHostedURLProtocol.handler = { request in
            let responseURL = request.url!
            if responseURL.path == "/api/health" {
                let resp = HTTPURLResponse(url: responseURL, statusCode: 404, httpVersion: nil, headerFields: nil)!
                return (resp, Data())
            }
            let resp = HTTPURLResponse(url: responseURL, statusCode: 401, httpVersion: nil, headerFields: nil)!
            return (resp, Data())
        }
        let authSnap = await store.probeServer(baseURL: url, cookie: nil, bearerToken: nil)
        XCTAssertTrue(authSnap.isReachable)
        XCTAssertEqual(authSnap.requiresAuth, true)
    }

    func testAPIClientUsesSelfHostedHeadersWithoutOfficialReferer() async throws {
        let (defaults, suite) = makeDefaults("headers")
        defer { defaults.removePersistentDomain(forName: suite) }

        let policy = EndpointRoutingPolicy()
        let store = SelfHostedServerStore(defaults: defaults, keychain: FakeKeychain())
        store.attachRoutingPolicy(policy)
        store.setEnabled(true)

        let profile = SelfHostedServerProfile(
            name: "NAS",
            baseURLString: "http://192.168.1.99:8888",
            username: "reader",
            requiresAuth: true
        )
        store.upsertServer(profile, token: "secret-jwt", cookie: "edge=ok", activateImmediately: true)

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockSelfHostedURLProtocol.self]
        let session = URLSession(configuration: config)
        let client = APIClient(session: session, policy: policy)

        let capturedHeadersBox = LockedBox<[String: String]>([:])
        MockSelfHostedURLProtocol.handler = { request in
            let headers = request.allHTTPHeaderFields ?? [:]
            capturedHeadersBox.withValue { $0 = headers }
            let body = #"{"works":[],"pagination":{"currentPage":1,"pageSize":20,"totalCount":0}}"#
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, Data(body.utf8))
        }

        let api = AsmrAPI(client: client)
        let result = try await api.getWorks(page: 1, pageSize: 20)
        let capturedHeaders = capturedHeadersBox.withValue { $0 }
        XCTAssertTrue(result.works.isEmpty)
        XCTAssertEqual(capturedHeaders["Authorization"], "Bearer secret-jwt")
        XCTAssertEqual(capturedHeaders["Cookie"], "edge=ok")
        XCTAssertEqual(capturedHeaders["User-Agent"], "Neiro")
        XCTAssertNil(capturedHeaders["Referer"])
        XCTAssertNil(capturedHeaders["Origin"])

        // 确认媒体路由也不带官网 Referer。
        let mediaRoute = client.preferredMediaRoute
        XCTAssertTrue(mediaRoute.isSelfHosted)
        XCTAssertEqual(mediaRoute.userAgent, "Neiro")
        XCTAssertEqual(mediaRoute.headers["Authorization"], "Bearer secret-jwt")
        XCTAssertNil(mediaRoute.headers["Referer"])
        XCTAssertTrue(mediaRoute.persistsListeningHistory)
        XCTAssertTrue(mediaRoute.persistsResumeCheckpoint)
    }

    func testSearchHistoryIsolationBetweenOfficialAndSelfHostedScopes() {
        let (defaults, suite) = makeDefaults("searchHistory")
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertEqual(SearchHistoryStore.storageKey(forScope: nil), "neiro.search.history.v1")
        XCTAssertEqual(SearchHistoryStore.storageKey(forScope: "guest"), "neiro.search.history.v1")
        XCTAssertEqual(SearchHistoryStore.storageKey(forScope: "acc_123"), "neiro.search.history.v1")

        let serverScope = "selfhosted_11111111-1111-1111-1111-111111111111"
        XCTAssertEqual(
            SearchHistoryStore.storageKey(forScope: serverScope),
            "neiro.search.history.v1.\(serverScope)"
        )

        SearchHistoryStore.shared.replaceEntries(["nas-tag", "asmr"], forScope: serverScope, defaults: defaults)
        SearchHistoryStore.shared.replaceEntries(["official-tag"], forScope: "acc_123", defaults: defaults)

        XCTAssertEqual(
            SearchHistoryStore.shared.entries(forScope: serverScope, defaults: defaults),
            ["nas-tag", "asmr"]
        )
        XCTAssertEqual(
            SearchHistoryStore.shared.entries(forScope: "acc_123", defaults: defaults),
            ["official-tag"]
        )
    }

    func testBackupPayloadV3ExcludesSecretsAndAccountScopeEnumeratesFolders() throws {
        let (defaults, suite) = makeDefaults("backup")
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = SelfHostedServerStore(defaults: defaults, keychain: FakeKeychain())
        store.setEnabled(true)
        let profile = SelfHostedServerProfile(
            name: "Home NAS",
            baseURLString: "http://192.168.1.10:8888",
            username: "aizawa",
            requiresAuth: true
        )
        store.upsertServer(profile, token: "secret-jwt-token", cookie: "cf=secret", activateImmediately: true)
        store.updateListeningSeconds(5400, forServerID: profile.id)
        XCTAssertEqual(store.listeningSeconds(forServerID: profile.id), 5400)

        let scoped = BackupScopedStorage(
            scopeKey: profile.storageAccountKey,
            bookmarks: [],
            sessions: [],
            histories: [],
            checkpoints: [
                BackupCheckpointRecord(
                    workID: 1001,
                    trackHash: "h1",
                    trackTitle: "Track 1",
                    position: 120,
                    duration: 600,
                    queueIndex: 0,
                    revision: 1
                )
            ],
            footprints: nil,
            searchHistory: ["nas-only"]
        )

        let payload = NeiroBackupPayload(
            bookmarks: [],
            sessions: [],
            histories: [],
            customCoverJPEGData: nil,
            preferences: [SelfHostedServerStore.enabledStorageKey: "true"],
            typedPreferences: [SelfHostedServerStore.enabledStorageKey: .bool(true)],
            selfHostedServers: [profile],
            scopedStorages: [scoped]
        )

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(payload)
        let jsonString = String(data: data, encoding: .utf8) ?? ""
        XCTAssertTrue(jsonString.contains("Home NAS"))
        XCTAssertTrue(jsonString.contains(profile.storageAccountKey))
        XCTAssertFalse(jsonString.contains("secret-jwt-token"))
        XCTAssertFalse(jsonString.contains("cf=secret"))

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(NeiroBackupPayload.self, from: data)
        XCTAssertEqual(decoded.selfHostedServers, [profile])
        XCTAssertEqual(decoded.scopedStorages?.first?.scopeKey, profile.storageAccountKey)
        XCTAssertEqual(decoded.scopedStorages?.first?.searchHistory, ["nas-only"])

        let restoredOther = SelfHostedServerProfile(name: "Backup NAS", baseURLString: "https://nas.example.com")
        store.restoreFromBackup([restoredOther], isEnabled: true)
        XCTAssertEqual(store.servers, [restoredOther])
        XCTAssertNil(store.activeServerID)
        XCTAssertNil(store.listeningSeconds(forServerID: profile.id))

        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("neiro-scope-enum-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }
        if let guestDir = AccountStorageScope.scopeDirectory(forAccountKey: nil, base: tempBase),
           let serverDir = AccountStorageScope.scopeDirectory(forAccountKey: profile.storageAccountKey, base: tempBase) {
            try FileManager.default.createDirectory(at: guestDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: serverDir, withIntermediateDirectories: true)
            let keys = AccountStorageScope.allExistingScopeKeys(base: tempBase)
            XCTAssertTrue(keys.contains(AccountStorageScope.guestFolderName))
            XCTAssertTrue(keys.contains(profile.storageAccountKey))
        }
    }

    func testSelfHostedOrderCreatedAtAndSearchFallbackOn400And404() async throws {
        let (defaults, suite) = makeDefaults("dialect")
        defer { defaults.removePersistentDomain(forName: suite) }

        let policy = EndpointRoutingPolicy()
        let store = SelfHostedServerStore(defaults: defaults, keychain: FakeKeychain())
        store.attachRoutingPolicy(policy)
        store.setEnabled(true)

        let profile = SelfHostedServerProfile(
            name: "Kikoeru Fork",
            baseURLString: "https://kikoeru.example.com"
        )
        store.upsertServer(profile, token: nil, cookie: nil, activateImmediately: true)

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockSelfHostedURLProtocol.self]
        let session = URLSession(configuration: config)
        let client = APIClient(session: session, policy: policy)
        let api = AsmrAPI(client: client)

        let seenOrdersBox = LockedBox<[String]>([])
        MockSelfHostedURLProtocol.handler = { request in
            let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
            let orderParam = components.queryItems?.first(where: { $0.name == "order" })?.value ?? ""
            seenOrdersBox.withValue { $0.append(orderParam) }
            if orderParam == "created_at" {
                let errBody = #"{"errors":[{"msg":"Invalid value"}]}"#
                let resp = HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!
                return (resp, Data(errBody.utf8))
            }
            let okBody = #"{"works":[],"pagination":{"currentPage":1,"pageSize":12,"totalCount":0}}"#
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, Data(okBody.utf8))
        }

        let worksResp = try await api.getWorks(page: 1, pageSize: 20, order: .createdAt, sort: .desc)
        XCTAssertEqual(worksResp.pagination.pageSize, 12)
        XCTAssertEqual(seenOrdersBox.withValue { $0 }, ["created_at", "create_date"])

        let searchPathsBox = LockedBox<[String]>([])
        MockSelfHostedURLProtocol.handler = { request in
            let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
            searchPathsBox.withValue { $0.append(components.path) }
            if components.path.hasPrefix("/api/search/") {
                let resp = HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!
                return (resp, Data("Not Found".utf8))
            }
            XCTAssertEqual(components.queryItems?.first(where: { $0.name == "keyword" })?.value, "asmr")
            let okBody = #"{"works":[],"pagination":{"currentPage":1,"pageSize":12,"totalCount":0}}"#
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, Data(okBody.utf8))
        }

        let searchResp = try await api.search(expression: "asmr", order: .createdAt)
        XCTAssertTrue(searchResp.works.isEmpty)
        XCTAssertEqual(searchPathsBox.withValue { $0 }, ["/api/search/asmr", "/api/search"])
    }

    func testAppNetworkSessionsBypassProxyStripsConfiguredProxy() throws {
        let baseSession = AppNetworkSessions.shared.make(configuration: .ephemeral)
        defer { AppNetworkSessions.shared.invalidate(baseSession) }

        let directSession = try AppNetworkSessions.shared.current(baseSession, bypassProxy: true)
        XCTAssertNil(directSession.configuration.connectionProxyDictionary)
    }

    func testSelfHostedPlaylistsRESTAdapterAndCreateEditDelete() async throws {
        let (defaults, suite) = makeDefaults("playlists")
        defer { defaults.removePersistentDomain(forName: suite) }

        let policy = EndpointRoutingPolicy()
        let store = SelfHostedServerStore(defaults: defaults, keychain: FakeKeychain())
        store.attachRoutingPolicy(policy)
        store.setEnabled(true)

        let profile = SelfHostedServerProfile(
            name: "Number178 NAS",
            baseURLString: "https://nas.example.com",
            username: nil,
            requiresAuth: false
        )
        store.upsertServer(profile, token: nil, cookie: nil, activateImmediately: true)

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockSelfHostedURLProtocol.self]
        let session = URLSession(configuration: config)
        let client = APIClient(session: session, policy: policy)
        let api = AsmrAPI(client: client)

        MockSelfHostedURLProtocol.handler = { request in
            let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
            let method = request.httpMethod ?? "GET"

            let bodyJSON: String
            switch (method, components.path) {
            case ("GET", "/api/playlists") where components.query?.contains("workId=") == true:
                bodyJSON = #"{"playlists":[{"id":7,"name":"收藏夜听","description":"","workCount":2,"coverWorkId":101,"coverType":"work","containsWork":true}]}"#
            case ("GET", "/api/playlists"):
                bodyJSON = #"{"playlists":[{"id":7,"name":"收藏夜听","description":"晚安","workCount":2,"coverWorkId":101,"coverType":"work"}]}"#
            case ("POST", "/api/playlists"):
                bodyJSON = #"{"playlist":{"id":8,"name":"新列表","description":"desc","workCount":0,"coverWorkId":null,"coverType":"none"}}"#
            case ("PUT", "/api/playlists/7"):
                bodyJSON = #"{"playlist":{"id":7,"name":"改名后","description":"新描述","workCount":2,"coverWorkId":101,"coverType":"work"}}"#
            case ("GET", "/api/playlists/7"):
                bodyJSON = #"{"playlist":{"id":7,"name":"收藏夜听","description":"晚安","workCount":1,"coverWorkId":101,"coverType":"work"},"works":[{"id":101,"title":"Work 101"}],"totalCount":1}"#
            case ("POST", "/api/playlists/7/works"):
                bodyJSON = #"{"added":1,"total":3}"#
            case ("DELETE", "/api/playlists/7/works/101"):
                bodyJSON = #"{"removed":true}"#
            case ("DELETE", "/api/playlists/7"):
                bodyJSON = #"{"message":"删除播放列表成功"}"#
            default:
                let resp = HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!
                return (resp, Data("Not Found".utf8))
            }
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, Data(bodyJSON.utf8))
        }

        let listResp = try await api.getUserPlaylists()
        XCTAssertEqual(listResp.playlists.first?.id, "7")
        XCTAssertEqual(listResp.playlists.first?.worksCount, 2)
        XCTAssertEqual(listResp.playlists.first?.latestWorkID, 101)
        XCTAssertTrue(listResp.playlists.first?.canManageWorks(by: "admin") == true)
        XCTAssertTrue(listResp.playlists.first?.canEditMetadata(by: "admin") == true)
        XCTAssertTrue(listResp.playlists.first?.canDelete(by: "admin") == true)

        let membershipResp = try await api.getWorkPlaylistMembership(workID: 101)
        XCTAssertEqual(membershipResp.playlists.first?.id, "7")
        XCTAssertEqual(membershipResp.playlists.first?.exist, true)

        let created = try await api.createPlaylist(name: "新列表", description: "desc")
        XCTAssertEqual(created.id, "8")

        let detail = try await api.getPlaylistWorks(id: "7", page: 1, pageSize: 20)
        XCTAssertEqual(detail.works.map(\.id), [101])

        let edited = try await api.editPlaylistMetadata(id: "7", name: "改名后", privacy: 0, description: "新描述")
        XCTAssertEqual(edited.name, "改名后")

        try await api.addWorksToPlaylist(playlistID: "7", works: [202])
        try await api.removeWorksFromPlaylist(playlistID: "7", works: [101])
        let deleted = try await api.deletePlaylist(id: "7")
        XCTAssertEqual(deleted.id, "7")
    }

    func testLoginToServerAcceptsTokenOnlyResponseWithoutUserObject() async throws {
        let (defaults, suite) = makeDefaults("tokenOnlyLogin")
        defer { defaults.removePersistentDomain(forName: suite) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockSelfHostedURLProtocol.self]
        let session = URLSession(configuration: config)
        let store = SelfHostedServerStore(defaults: defaults, keychain: FakeKeychain(), session: session)

        MockSelfHostedURLProtocol.handler = { request in
            let path = request.url?.path ?? ""
            if request.httpMethod == "POST", path == "/api/auth/me" {
                let body = #"{"token":"jwt-only-token"}"#
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (resp, Data(body.utf8))
            }
            if request.httpMethod == "GET", path == "/api/auth/me" {
                let authHeader = request.value(forHTTPHeaderField: "Authorization")
                let body = authHeader == "Bearer jwt-only-token"
                    ? #"{"user":{"name":"admin","group":"administrator"},"auth":true}"#
                    : #"{"error":"unauthorized"}"#
                let code = authHeader == "Bearer jwt-only-token" ? 200 : 401
                let resp = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!
                return (resp, Data(body.utf8))
            }
            let resp = HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!
            return (resp, Data())
        }

        let loginResult = try await store.loginToServer(
            baseURL: URL(string: "https://kikoeru.example.com")!,
            username: "admin",
            password: "secret",
            cookie: nil
        )
        XCTAssertEqual(loginResult.token, "jwt-only-token")
        XCTAssertEqual(loginResult.user.name, "admin")
        XCTAssertEqual(loginResult.user.group, "administrator")
        XCTAssertTrue(loginResult.user.loggedIn)
    }

    func testResolveRelativeMediaURLAndAdvanceSearchMapping() {
        let base = URL(string: "https://kikoeru.example.com")!
        XCTAssertEqual(
            SelfHostedServerStore.resolveURLString("/api/media/stream/1758486/1", against: base)?.absoluteString,
            "https://kikoeru.example.com/api/media/stream/1758486/1"
        )
        XCTAssertEqual(
            SelfHostedServerStore.resolveURLString("https://cdn.example.com/a.vtt", against: base)?.absoluteString,
            "https://cdn.example.com/a.vtt"
        )

        let tags = [SearchEntity(id: "46", name: "后宫", count: 1)]
        let vas = [SearchEntity(id: "va-uuid-1", name: "山田じぇみ子", count: 1)]
        let circles = [SearchEntity(id: "1014168", name: "才色兼ビッチ", count: 1)]
        let json = SearchViewModel.selfHostedAdvanceSearchJSON(
            tokens: [
                .structured(namespace: .tag, value: "后宫", negated: false),
                .structured(namespace: .va, value: "山田じぇみ子", negated: false),
                .plainText("双胞胎")
            ],
            tags: tags,
            vas: vas,
            circles: circles
        )
        XCTAssertNotNil(json)
        XCTAssertTrue(json?.contains("\"t\":3") == true)
        XCTAssertTrue(json?.contains("\"d\":46") == true)
        XCTAssertTrue(json?.contains("\"va-uuid-1\"") == true)
        XCTAssertTrue(json?.contains("\"双胞胎\"") == true)
    }

    func testMarkTokenInvalidatedRaceProtectionAndProbeNullUser() async {
        let (defaults, suite) = makeDefaults("tokenInvalidation")
        defer { defaults.removePersistentDomain(forName: suite) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockSelfHostedURLProtocol.self]
        let session = URLSession(configuration: config)
        let store = SelfHostedServerStore(defaults: defaults, keychain: FakeKeychain(), session: session)
        store.setEnabled(true)

        let profile = SelfHostedServerProfile(
            name: "Auth NAS",
            baseURLString: "https://kikoeru.example.com",
            username: "admin",
            requiresAuth: true
        )
        store.upsertServer(profile, token: "fresh-token", cookie: nil, activateImmediately: true)
        XCTAssertTrue(store.isActiveServerAuthenticated)

        // 过期无认证请求的迟到 401 不能误删新保存的凭据。
        store.markTokenInvalidated(forServerID: profile.id, matchingToken: nil)
        XCTAssertTrue(store.hasSavedToken(forServerID: profile.id))
        XCTAssertTrue(store.isActiveServerAuthenticated)

        // 仅当匹配到已失效令牌时才撤销。
        store.markTokenInvalidated(forServerID: profile.id, matchingToken: "fresh-token")
        XCTAssertFalse(store.hasSavedToken(forServerID: profile.id))
        XCTAssertFalse(store.isActiveServerAuthenticated)
        XCTAssertEqual(store.snapshots[profile.id]?.requiresAuth, true)

        MockSelfHostedURLProtocol.handler = { request in
            let path = request.url?.path ?? ""
            if path == "/api/health" {
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (resp, Data("OK".utf8))
            }
            let body = #"{"auth":true,"user":null}"#
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, Data(body.utf8))
        }
        let probe = await store.probeServer(
            baseURL: URL(string: "https://kikoeru.example.com")!,
            cookie: nil,
            bearerToken: nil
        )
        XCTAssertTrue(probe.isReachable)
        XCTAssertEqual(probe.requiresAuth, true)
    }

    func testResolveURLSubpathAudioTrackAndNSFWQueryDeduplication() async throws {
        let subpathBase = URL(string: "https://example.com/kikoeru")!
        XCTAssertEqual(
            SelfHostedServerStore.resolveURLString("/api/media/stream/1758486/0", against: subpathBase)?.absoluteString,
            "https://example.com/kikoeru/api/media/stream/1758486/0"
        )

        let node = try TrackNode(
            type: .audio,
            title: "Track 1",
            hash: "singlepart",
            mediaStreamUrl: "/api/media/stream/1758486/0"
        )
        let hostBase = URL(string: "https://kikoeru.example.com")!
        let selfHostedTrack = AudioTrack(
            from: node,
            workId: 1758486,
            baseURL: hostBase,
            artworkUrl: nil,
            mediaRoute: .selfHosted(headers: ["Authorization": "Bearer t1"])
        )
        XCTAssertEqual(selfHostedTrack?.streamUrl, "https://kikoeru.example.com/api/media/stream/1758486/0")
        let officialTrack = AudioTrack(
            from: node,
            workId: 1758486,
            baseURL: hostBase,
            artworkUrl: nil,
            mediaRoute: .asmrOne
        )
        XCTAssertNil(officialTrack)

        let (defaults, suite) = makeDefaults("nsfwQuery")
        defer { defaults.removePersistentDomain(forName: suite) }

        let policy = EndpointRoutingPolicy()
        let store = SelfHostedServerStore(defaults: defaults, keychain: FakeKeychain())
        store.attachRoutingPolicy(policy)
        store.setEnabled(true)
        let profile = SelfHostedServerProfile(name: "NAS", baseURLString: "https://kikoeru.example.com")
        store.upsertServer(profile, token: nil, cookie: nil, activateImmediately: true)

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockSelfHostedURLProtocol.self]
        let session = URLSession(configuration: config)
        let client = APIClient(session: session, policy: policy)
        let api = AsmrAPI(client: client)

        let capturedNSFWBox = LockedBox<[String]>([])
        MockSelfHostedURLProtocol.handler = { request in
            let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
            let params = (components.queryItems ?? []).filter { $0.name == "nsfw" }.compactMap(\.value)
            capturedNSFWBox.withValue { $0 = params }
            let okBody = #"{"works":[],"pagination":{"currentPage":1,"pageSize":12,"totalCount":0}}"#
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, Data(okBody.utf8))
        }
        _ = try await api.getWorks(order: .nsfw, sort: .desc, nsfw: 1)
        XCTAssertEqual(capturedNSFWBox.withValue { $0 }, ["1"])
    }

    func testSelfHostedPlaylistCountPersistenceAndAvatarKey() {
        let (defaults, suite) = makeDefaults("avatarAndCount")
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = SelfHostedServerStore(defaults: defaults, keychain: FakeKeychain())
        let profile = SelfHostedServerProfile(name: "Kikoeru", baseURLString: "https://kiko.example.com")
        store.upsertServer(profile, token: nil, cookie: nil, activateImmediately: false)
        store.updateOwnedPlaylistCount(4, forServerID: profile.id)
        XCTAssertEqual(store.ownedPlaylistCount(forServerID: profile.id), 4)

        let reloaded = SelfHostedServerStore(defaults: defaults, keychain: FakeKeychain())
        XCTAssertEqual(reloaded.ownedPlaylistCount(forServerID: profile.id), 4)

        reloaded.removeServer(id: profile.id)
        XCTAssertNil(reloaded.ownedPlaylistCount(forServerID: profile.id))

        let key = AvatarStore.selfHostedAccountKey(serverID: profile.id)
        XCTAssertEqual(key, "selfhosted-\(profile.id.uuidString)")
    }

    func testMoveServersReordersAndPersists() {
        let (defaults, suite) = makeDefaults("moveServers")
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = SelfHostedServerStore(defaults: defaults, keychain: FakeKeychain())
        let first = SelfHostedServerProfile(name: "Server A", baseURLString: "https://a.example.com")
        let second = SelfHostedServerProfile(name: "Server B", baseURLString: "https://b.example.com")
        let third = SelfHostedServerProfile(name: "Server C", baseURLString: "https://c.example.com")
        store.upsertServer(first, token: nil, cookie: nil, activateImmediately: false)
        store.upsertServer(second, token: nil, cookie: nil, activateImmediately: false)
        store.upsertServer(third, token: nil, cookie: nil, activateImmediately: false)
        XCTAssertEqual(store.servers.map(\.name), ["Server A", "Server B", "Server C"])

        store.moveServers(fromOffsets: IndexSet(integer: 0), toOffset: 3)
        XCTAssertEqual(store.servers.map(\.name), ["Server B", "Server C", "Server A"])

        let reloaded = SelfHostedServerStore(defaults: defaults, keychain: FakeKeychain())
        XCTAssertEqual(reloaded.servers.map(\.name), ["Server B", "Server C", "Server A"])
    }

    func testRouteOverrideMatchesSavedServerByURLWhenInactive() {
        let (defaults, suite) = makeDefaults("urlRouteMatch")
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = SelfHostedServerStore(defaults: defaults, keychain: FakeKeychain())
        store.setEnabled(true)
        let primary = SelfHostedServerProfile(
            name: "Media",
            baseURLString: "https://media.example.com",
            username: "admin",
            requiresAuth: true
        )
        let subpath = SelfHostedServerProfile(
            name: "Sub",
            baseURLString: "https://media.example.com/kiko/",
            username: "sub",
            requiresAuth: true
        )
        store.upsertServer(primary, token: "jwt-primary", cookie: "c=1", activateImmediately: true)
        store.upsertServer(subpath, token: "jwt-sub", cookie: nil, activateImmediately: false)

        // 切回官方主站后 activeServer 为 nil，按 URL 仍能匹配已配置自建服的鉴权头。
        store.selectOfficialCluster()
        XCTAssertNil(store.activeServer)

        let rootCover = URL(string: "https://media.example.com:443/api/cover/31?type=main")
        let rootMatch = store.routeOverride(forURL: rootCover)
        XCTAssertEqual(rootMatch?.serverID, primary.id)
        XCTAssertEqual(
            rootMatch?.additionalHeaders,
            ["Authorization": "Bearer jwt-primary", "Cookie": "c=1"]
        )
        XCTAssertEqual(
            store.imageRequestContext(forURL: rootCover),
            .selfHosted(headers: ["Authorization": "Bearer jwt-primary", "Cookie": "c=1"])
        )

        let subStream = URL(string: "https://media.example.com/kiko/api/media/stream/9/0")
        let subMatch = store.routeOverride(forURL: subStream)
        XCTAssertEqual(subMatch?.serverID, subpath.id)
        XCTAssertEqual(subMatch?.additionalHeaders, ["Authorization": "Bearer jwt-sub"])

        let officialCover = URL(string: "https://api.asmr-200.com/api/cover/123.jpg")
        XCTAssertNil(store.routeOverride(forURL: officialCover))
        XCTAssertEqual(store.imageRequestContext(forURL: officialCover), .asmrOne)
    }

    func testTrackFallbackArtworkAvoidsNeiroLogoForSelfHostedAndOfficialTracks() {
        let selfHostedTrack = AudioTrack(
            id: "sh-1",
            title: "Track 1",
            streamUrl: "https://media.example.com/api/media/stream/1/0",
            mediaRoute: .selfHosted(headers: [:])
        )
        XCTAssertNil(ExternalFallbackArtwork.image(for: selfHostedTrack))

        let officialTrack = AudioTrack(
            id: "off-1",
            title: "Official Track",
            streamUrl: "https://api.asmr.one/api/media/stream/1/0",
            mediaRoute: .asmrOne
        )
        XCTAssertNil(ExternalFallbackArtwork.image(for: officialTrack))

        let localTrack = AudioTrack(
            id: "loc-1",
            title: "Local Track",
            streamUrl: "file:///tmp/test.mp3",
            mediaRoute: .local
        )
        XCTAssertNotNil(ExternalFallbackArtwork.image(for: localTrack))

        let mount = SourceMountIdentity(
            providerID: ExternalSourceID.alistProvider,
            instanceID: ExternalSourceID.alistRainyAsmrInstance,
            rawWorkKey: "va/test",
            catalogRJ: nil,
            sourcePageURL: nil,
            coverURL: nil
        )
        let externalTrack = AudioTrack(
            id: "ext-1",
            title: "External Track",
            streamUrl: "https://rainyasmr.com/file.mp3",
            sourceMount: mount,
            mediaRoute: .external(ExternalMediaRoute(
                headers: [:],
                userAgent: "Neiro",
                supportsByteRangeCache: false,
                supportsAudioEffects: false,
                requiresPerPlaybackResolution: false
            ))
        )
        XCTAssertNotNil(ExternalFallbackArtwork.image(for: externalTrack))
    }

    func testLegacyStandbyTrackMatchingSelfHostedURLResolvesSelfHostedContext() {
        let legacySelfHostedTrack = AudioTrack(
            id: "legacy-sh-1",
            title: "Legacy SelfHosted",
            streamUrl: "https://media.example.test/api/media/stream/1/2",
            artworkUrl: "https://media.example.test/api/cover/default",
            workId: 1,
            hash: "1/2",
            mediaRoute: .asmrOne
        )
        let (defaults, suite) = makeDefaults("legacyStandbyMatch")
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SelfHostedServerStore(defaults: defaults, keychain: FakeKeychain())

        // 未匹配已配置自建节点时仍保持 official context。
        XCTAssertEqual(legacySelfHostedTrack.liveImageRequestContext(using: store), .asmrOne)

        let idA = UUID()
        let idB = UUID()

        store.setEnabled(true)
        let profileNoToken = SelfHostedServerProfile(
            id: idA,
            name: "No Token",
            baseURLString: "https://media.example.test",
            requiresAuth: true
        )
        let profileWithToken = SelfHostedServerProfile(
            id: idB,
            name: "With Token",
            baseURLString: "https://media.example.test",
            username: "user",
            requiresAuth: true
        )
        store.upsertServer(profileNoToken, token: nil, cookie: nil, activateImmediately: false)
        store.upsertServer(profileWithToken, token: "jwt-valid", cookie: nil, activateImmediately: false)
        store.selectOfficialCluster()

        let matched = store.routeOverride(forURL: URL(string: "https://media.example.test/api/cover/default"))
        XCTAssertEqual(matched?.serverID, idB)
        XCTAssertEqual(matched?.additionalHeaders["Authorization"], "Bearer jwt-valid")
        let resolvedContext = legacySelfHostedTrack.liveImageRequestContext(using: store)
        XCTAssertTrue(resolvedContext.isSelfHosted)
        XCTAssertEqual(
            resolvedContext.additionalHeaders["Authorization"],
            "Bearer jwt-valid"
        )
    }

    func testOfficialAuthEndpointsIgnoreActiveSelfHostedOverride() async throws {
        let (defaults, suite) = makeDefaults("officialAuthIsolation")
        defer { defaults.removePersistentDomain(forName: suite) }

        let policy = EndpointRoutingPolicy()
        policy.bindAuthority(.official)
        let store = SelfHostedServerStore(defaults: defaults, keychain: FakeKeychain())
        store.attachRoutingPolicy(policy)
        store.setEnabled(true)

        let profile = SelfHostedServerProfile(
            name: "Custom Kikoeru",
            baseURLString: "https://selfhosted.example.test",
            username: "ServerUser",
            requiresAuth: true
        )
        store.upsertServer(profile, token: "sh-token", cookie: nil, activateImmediately: true)

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockSelfHostedURLProtocol.self]
        let session = URLSession(configuration: config)
        let client = APIClient(session: session, policy: policy)
        client.configureAuth(tokenProvider: { "official-jwt" }, onUnauthorized: {})
        let api = AsmrAPI(client: client)

        let requestedHosts = LockedBox<[String]>([])
        MockSelfHostedURLProtocol.handler = { request in
            let url = request.url!
            let host = url.host ?? ""
            requestedHosts.withValue { $0.append(host) }
            if host == "selfhosted.example.test" {
                let worksJSON = #"{"works":[],"pagination":{"currentPage":1,"pageSize":20,"totalCount":0}}"#
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (resp, Data(worksJSON.utf8))
            }
            if request.httpMethod == "POST" {
                let loginJSON = #"{"token":"official-new","user":{"loggedIn":true,"name":"PrimaryUser","email":null,"group":"user","recommenderUuid":null}}"#
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (resp, Data(loginJSON.utf8))
            }
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer official-jwt")
            let meJSON = #"{"auth":true,"user":{"loggedIn":true,"name":"PrimaryUser","email":null,"group":"user","recommenderUuid":null},"reg":false}"#
            let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, Data(meJSON.utf8))
        }

        _ = try await api.getWorks(page: 1, pageSize: 20)
        let meBound = try await api.getCurrentUserWithEndpoint()
        let loginBound = try await api.loginWithEndpoint(name: "PrimaryUser", password: "secret")

        XCTAssertEqual(meBound.endpoint.kind, .official)
        XCTAssertEqual(meBound.value.user.name, "PrimaryUser")
        XCTAssertEqual(loginBound.endpoint.kind, .official)
        XCTAssertEqual(loginBound.value.user.name, "PrimaryUser")
        XCTAssertEqual(requestedHosts.withValue { $0 }, ["selfhosted.example.test", "api.asmr.one", "api.asmr.one"])
    }

    func testCatalogCodeValidationAndAudioTrackDetailAndHistoryGating() {
        XCTAssertTrue(Work.isRealCatalogCode("RJ01496665"))
        XCTAssertTrue(Work.isRealCatalogCode("vj012345"))
        XCTAssertTrue(Work.isRealCatalogCode("  BJ12345678  "))
        XCTAssertFalse(Work.isRealCatalogCode("TG-581"))
        XCTAssertFalse(Work.isRealCatalogCode("119"))
        XCTAssertFalse(Work.isRealCatalogCode("RJ123"))
        XCTAssertFalse(Work.isRealCatalogCode(""))
        XCTAssertFalse(Work.isRealCatalogCode(nil))

        let selfHostedRJ = AudioTrack(
            id: "sh-rj",
            title: "track1.mp3",
            streamUrl: "https://selfhosted.example.test/api/media/stream/1496665/1",
            workId: 1496665,
            sourceId: "RJ01496665",
            hash: "1496665/1",
            mediaRoute: .selfHosted(headers: [:]),
            isFromDirectoryTree: false
        )
        XCTAssertTrue(selfHostedRJ.supportsResumeHistoryPersistence)
        XCTAssertTrue(selfHostedRJ.canOpenWorkDetail)

        let selfHostedTG = AudioTrack(
            id: "sh-tg",
            title: "voice.mp3",
            streamUrl: "https://selfhosted.example.test/api/media/stream/581/1",
            workId: 581,
            sourceId: "TG-581",
            hash: "581/1",
            mediaRoute: .selfHosted(headers: [:]),
            isFromDirectoryTree: false
        )
        XCTAssertFalse(selfHostedTG.supportsResumeHistoryPersistence)
        XCTAssertFalse(selfHostedTG.canOpenWorkDetail)

        let selfHostedDir = AudioTrack(
            id: "sh-dir",
            title: "dir.mp3",
            streamUrl: "https://selfhosted.example.test/api/media/stream/119/1",
            workId: 119,
            sourceId: nil,
            hash: "119/1",
            mediaRoute: .selfHosted(headers: [:]),
            isFromDirectoryTree: true
        )
        XCTAssertFalse(selfHostedDir.supportsResumeHistoryPersistence)
        XCTAssertFalse(selfHostedDir.canOpenWorkDetail)

        let localNoRJ = AudioTrack(
            id: "local-1",
            title: "local.mp3",
            streamUrl: nil,
            workId: -101,
            sourceId: nil,
            hash: "local/uuid/1",
            mediaRoute: .local,
            isFromDirectoryTree: false
        )
        XCTAssertTrue(localNoRJ.supportsResumeHistoryPersistence)
        XCTAssertTrue(localNoRJ.canOpenWorkDetail)

        // 经典 Kikoeru（omit source_id，仅以 6~8 位 RJ 整数 ID 标识）保留完整详情、封面与续听资格。
        let classicKikoeruTrack = AudioTrack(
            id: "kikoeru-1758486",
            title: "Track01.wav",
            streamUrl: "https://selfhosted.example.test/api/media/stream/1758486/1",
            workId: 1758486,
            sourceId: nil,
            hash: "1758486/1",
            mediaRoute: .selfHosted(headers: [:]),
            isFromDirectoryTree: false
        )
        XCTAssertTrue(Work.isRealCatalogIdentity(workID: 1758486, sourceId: nil))
        XCTAssertFalse(Work.isRealCatalogIdentity(workID: 119, sourceId: nil))
        XCTAssertFalse(Work.isRealCatalogIdentity(workID: 1758486, sourceId: "TG-581"))
        XCTAssertTrue(classicKikoeruTrack.supportsResumeHistoryPersistence)
        XCTAssertTrue(classicKikoeruTrack.canOpenWorkDetail)
    }

    func testClassicKikoeruCatalogWorkUsesRichDetailAndExcludesTGWorks() throws {
        let classicJSON = #"{"id":1758486,"title":"Classic Kikoeru Work","rate_average_2dp":4.8,"dl_count":500}"#
        let classicWork = try JSONDecoder().decode(Work.self, from: Data(classicJSON.utf8))
        XCTAssertNil(classicWork.sourceId)
        XCTAssertTrue(classicWork.hasRealRJ)
        XCTAssertEqual(classicWork.displayId, "RJ01758486")
        XCTAssertFalse(WorkDetailView.resolvesSelfHostedFileTreeOnlyMode(isSelfHosted: true, work: classicWork))

        let lowIDCatalogJSON = #"{"id":54321,"title":"Older Classic RJ","price":1100}"#
        let lowIDCatalogWork = try JSONDecoder().decode(Work.self, from: Data(lowIDCatalogJSON.utf8))
        XCTAssertTrue(lowIDCatalogWork.hasRealRJ)
        XCTAssertFalse(WorkDetailView.resolvesSelfHostedFileTreeOnlyMode(isSelfHosted: true, work: lowIDCatalogWork))

        let tgWork = Work.seedPlaceholder(id: 581, title: "TG Work", sourceId: "TG-581")
        XCTAssertFalse(tgWork.hasRealRJ)
        XCTAssertTrue(WorkDetailView.resolvesSelfHostedFileTreeOnlyMode(isSelfHosted: true, work: tgWork))

        let orphanLowID = Work.seedPlaceholder(id: 119, title: "Orphan Bare Entry", sourceId: nil)
        XCTAssertFalse(orphanLowID.hasRealRJ)
        XCTAssertTrue(WorkDetailView.resolvesSelfHostedFileTreeOnlyMode(isSelfHosted: true, work: orphanLowID))
    }

    @MainActor
    func testContinueListeningEligibilityAndPlayerMenuGating() {
        let now = Date()
        let localRecord = WorkPlaybackHistoryRecord(from: WorkPlaybackHistory(
            workID: -10,
            lastTrackHash: "local/abc",
            lastPlayedAt: now,
            workTitle: "Local Audio",
            sourceID: "",
            createdAt: now,
            updatedAt: now
        ))
        XCTAssertTrue(ContinueListeningSection.isEligibleForContinueListening(
            localRecord,
            isSelfHosted: true,
            hasLocalRecord: true
        ))
        XCTAssertFalse(ContinueListeningSection.isEligibleForContinueListening(
            localRecord,
            isSelfHosted: true,
            hasLocalRecord: false
        ))

        let tgRecord = WorkPlaybackHistoryRecord(from: WorkPlaybackHistory(
            workID: 581,
            lastTrackHash: "581/1",
            lastPlayedAt: now,
            workTitle: "TG Stream",
            sourceID: "TG-581",
            createdAt: now,
            updatedAt: now
        ))
        XCTAssertFalse(ContinueListeningSection.isEligibleForContinueListening(
            tgRecord,
            isSelfHosted: true,
            hasLocalRecord: false
        ))

        let emptySelfHostedRecord = WorkPlaybackHistoryRecord(from: WorkPlaybackHistory(
            workID: 119,
            lastTrackHash: "119/1",
            lastPlayedAt: now,
            workTitle: "No RJ SelfHosted",
            sourceID: "",
            createdAt: now,
            updatedAt: now
        ))
        XCTAssertFalse(ContinueListeningSection.isEligibleForContinueListening(
            emptySelfHostedRecord,
            isSelfHosted: true,
            hasLocalRecord: false
        ))

        let realSelfHostedRJ = WorkPlaybackHistoryRecord(from: WorkPlaybackHistory(
            workID: 1496665,
            lastTrackHash: "1496665/1",
            lastPlayedAt: now,
            workTitle: "Valid RJ SelfHosted",
            sourceID: "RJ01496665",
            createdAt: now,
            updatedAt: now
        ))
        XCTAssertTrue(ContinueListeningSection.isEligibleForContinueListening(
            realSelfHostedRJ,
            isSelfHosted: true,
            hasLocalRecord: false
        ))

        let base = URL(string: "https://selfhosted.example.test")!
        let tgWork = Work.seedPlaceholder(id: 581, title: "TG Work", sourceId: "TG-581")
        let tgTrack = AudioTrack(
            id: "tg-1",
            title: "tg.mp3",
            streamUrl: "https://selfhosted.example.test/api/media/stream/581/1",
            workId: 581,
            sourceId: "TG-581",
            hash: "581/1",
            mediaRoute: .selfHosted(headers: [:]),
            isFromDirectoryTree: false
        )
        let tgMenu = PlayerMenuSnapshot.current(track: tgTrack, work: tgWork, selfHostedBaseURL: base)
        XCTAssertTrue(tgMenu.blocksWorkDetailNavigation)
        XCTAssertFalse(tgMenu.canViewDetail)

        let rjWork = Work.seedPlaceholder(id: 1496665, title: "RJ Work", sourceId: "RJ01496665")
        let rjTrack = AudioTrack(
            id: "rj-1",
            title: "rj.mp3",
            streamUrl: "https://selfhosted.example.test/api/media/stream/1496665/1",
            workId: 1496665,
            sourceId: "RJ01496665",
            hash: "1496665/1",
            mediaRoute: .selfHosted(headers: [:]),
            isFromDirectoryTree: false
        )
        let rjMenu = PlayerMenuSnapshot.current(track: rjTrack, work: rjWork, selfHostedBaseURL: base)
        XCTAssertFalse(rjMenu.blocksWorkDetailNavigation)
        XCTAssertTrue(rjMenu.canViewDetail)

        let classicRecord = WorkPlaybackHistoryRecord(from: WorkPlaybackHistory(
            workID: 1758486,
            lastTrackHash: "1758486/1",
            lastPlayedAt: now,
            workTitle: "Classic Kikoeru",
            sourceID: "",
            createdAt: now,
            updatedAt: now
        ))
        XCTAssertTrue(ContinueListeningSection.isEligibleForContinueListening(
            classicRecord,
            isSelfHosted: true,
            hasLocalRecord: false
        ))

        let classicWork = Work.seedPlaceholder(id: 1758486, title: "Classic Kikoeru", sourceId: nil)
        let classicTrack = AudioTrack(
            id: "classic-1",
            title: "Track01.wav",
            streamUrl: "https://selfhosted.example.test/api/media/stream/1758486/1",
            workId: 1758486,
            sourceId: nil,
            hash: "1758486/1",
            mediaRoute: .selfHosted(headers: [:]),
            isFromDirectoryTree: false
        )
        let classicMenu = PlayerMenuSnapshot.current(track: classicTrack, work: classicWork, selfHostedBaseURL: base)
        XCTAssertFalse(classicMenu.blocksWorkDetailNavigation)
        XCTAssertTrue(classicMenu.canViewDetail)
        XCTAssertEqual(classicMenu.displayID, "RJ01758486")
    }

    func testAsmrAPIErrorWorkNotFoundClassification() {
        XCTAssertTrue(AsmrAPIError.httpStatus(404, "").isWorkNotFound)
        XCTAssertTrue(AsmrAPIError.httpStatus(410, "").isWorkNotFound)
        XCTAssertFalse(AsmrAPIError.httpStatus(500, "").isWorkNotFound)
        XCTAssertFalse(AsmrAPIError.httpStatus(401, "").isWorkNotFound)
        XCTAssertFalse(AsmrAPIError.rateLimited(retryAfter: nil).isWorkNotFound)
        XCTAssertFalse(AsmrAPIError.transport(URLError(.timedOut)).isWorkNotFound)
    }

    @MainActor
    func testNonRJFormalCatalogCodeAndOriginRouting() throws {
        // DMM 同人编号应视为正式编目身份但不触发 DLsite 专属链接。
        XCTAssertEqual(Work.normalizedDMMDoujinCode("d_123456"), "D_123456")
        XCTAssertEqual(
            Work.dmmDoujinURL(for: "D_123456")?.absoluteString,
            "https://www.dmm.co.jp/dc/doujin/-/detail/=/cid=d_123456/"
        )
        let dmmWork = Work.seedPlaceholder(id: 801, title: "DMM Work", sourceId: "d_123456")
        XCTAssertFalse(dmmWork.hasRealRJ)
        XCTAssertTrue(dmmWork.hasFormalCatalogIdentity)
        XCTAssertEqual(dmmWork.copyableCatalogCode, "D_123456")
        XCTAssertEqual(dmmWork.catalogCopyTitleKey, "复制编号")
        XCTAssertFalse(WorkDetailView.resolvesSelfHostedFileTreeOnlyMode(isSelfHosted: true, work: dmmWork))

        let dmmLink = ExternalWorkLinks(
            workID: 801,
            displayID: "d_123456",
            sourceURLString: nil,
            isSelfHostedSource: true
        ).dlsiteURL
        XCTAssertEqual(dmmLink?.host, "www.dmm.co.jp")

        // 商业编号在无元数据时按目录流水前缀兜底隔离（不硬编码 TG- 黑名单），有结构化编目元数据时放行正式详情。
        let bareCommercial = Work.seedPlaceholder(id: 802, title: "Bare Folder", sourceId: "DIR-10001")
        XCTAssertFalse(bareCommercial.hasFormalCatalogIdentity)
        XCTAssertTrue(WorkDetailView.resolvesSelfHostedFileTreeOnlyMode(isSelfHosted: true, work: bareCommercial))

        let richCommercialJSON = #"{"id":803,"source_id":"KICA-1234","title":"Commercial CD","circle":{"id":1,"name":"King Records"}}"#
        let richCommercial = try JSONDecoder().decode(Work.self, from: Data(richCommercialJSON.utf8))
        XCTAssertFalse(richCommercial.hasRealRJ)
        XCTAssertTrue(richCommercial.hasFormalCatalogIdentity)
        XCTAssertFalse(WorkDetailView.resolvesSelfHostedFileTreeOnlyMode(isSelfHosted: true, work: richCommercial))
        XCTAssertNil(ExternalWorkLinks(workID: 803, displayID: "KICA-1234", sourceURLString: nil, isSelfHostedSource: true).dlsiteURL)

        let commercialTrack = AudioTrack(
            id: "sh-comm",
            title: "01.flac",
            streamUrl: "https://selfhosted.example.test/api/media/stream/803/1",
            artist: "King Records",
            workId: 803,
            sourceId: "KICA-1234",
            hash: "803/1",
            mediaRoute: .selfHosted(headers: [:]),
            hasFormalCatalogMetadata: true
        )
        XCTAssertTrue(commercialTrack.supportsResumeHistoryPersistence)
        XCTAssertTrue(commercialTrack.canOpenWorkDetail)

        let bareFolderTrack = AudioTrack(
            id: "sh-dir-code",
            title: "voice.mp3",
            streamUrl: "https://selfhosted.example.test/api/media/stream/804/1",
            workId: 804,
            sourceId: "BOT-1024",
            hash: "804/1",
            mediaRoute: .selfHosted(headers: [:])
        )
        XCTAssertFalse(bareFolderTrack.supportsResumeHistoryPersistence)
        XCTAssertFalse(bareFolderTrack.canOpenWorkDetail)

        // 显式 APIOriginRoute 跨站固定校验。
        let client = APIClient(baseURL: URL(string: "https://api.asmr.one")!)
        let overrideA = SelfHostedRouteOverride(
            serverID: UUID(),
            baseURL: URL(string: "https://sh-a.example.test")!,
            displayName: "SH-A",
            username: nil,
            requiresAuth: false,
            bearerToken: nil,
            cookieHeader: nil
        )
        XCTAssertEqual(client.effectiveBaseURL(for: .official).host, "api.asmr.one")
        XCTAssertEqual(client.effectiveBaseURL(for: .selfHosted(overrideA)).host, "sh-a.example.test")
        XCTAssertTrue(CatalogSnapshotStore.scopeKey(for: client, originRoute: .official).hasPrefix("official:"))
        XCTAssertTrue(CatalogSnapshotStore.scopeKey(for: client, originRoute: .selfHosted(overrideA)).contains(overrideA.serverID.uuidString))
    }

    func testGenericSearchCapabilitiesDecodePersistAndFallbackForStandardKikoeru() throws {
        // 标准 Kikoeru 未返回扩展搜索字段时，仅启用通用内置筛选并禁用排除开关
        let standardProfile = SelfHostedServerProfile(name: "Vanilla", baseURLString: "https://kikoeru.example.test")
        XCTAssertEqual(standardProfile.resolvedSearchNamespaces, SelfHostedServerProfile.standardKikoeruSearchNamespaces)
        XCTAssertFalse(standardProfile.supportsExtendedSearchDSL)

        let payloadData = Data("""
        {
          "directories": true,
          "directoryLabel": "声优",
          "advancedSearchNamespaces": ["plain", "tag", "tagw", "circle", "va", "rate", "duration"],
          "supportsExcludeSearch": true
        }
        """.utf8)
        let payload = try JSONDecoder().decode(SelfHostedCapabilitiesPayload.self, from: payloadData)

        let (defaults, suite) = makeDefaults("searchcaps")
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SelfHostedServerStore(defaults: defaults, keychain: FakeKeychain())
        store.setEnabled(true)
        store.upsertServer(standardProfile, token: nil, cookie: nil, activateImmediately: true)
        store.applyCapabilities(payload, forServerID: standardProfile.id)

        let updated = try XCTUnwrap(store.server(forID: standardProfile.id))
        XCTAssertTrue(updated.supportsDirectories)
        XCTAssertEqual(updated.directoryLabel, "声优")
        XCTAssertEqual(updated.resolvedSearchNamespaces, ["plain", "tag", "tagw", "circle", "va", "rate", "duration"])
        XCTAssertTrue(updated.supportsExtendedSearchDSL)

        let fallbackQuery = SearchViewModel.standardKikoeruFallbackQuery(
            tokens: [
                .plainText("耳舐め"),
                .structured(namespace: .rate, value: "4.5", negated: false),
                .structured(namespace: .tag, value: "纯爱", negated: false),
                .excludeText("杂音")
            ],
            rawExpression: "耳舐め $rate:4.5$ $tag:纯爱$ -杂音"
        )
        XCTAssertEqual(fallbackQuery, "耳舐め 纯爱")
    }
}

private final class MockSelfHostedURLProtocol: URLProtocol {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)

    private static let lock = NSLock()
    nonisolated(unsafe) private static var storedHandler: Handler?

    static var handler: Handler? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storedHandler
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            storedHandler = newValue
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ initial: Value) {
        self.value = initial
    }

    func withValue<T>(_ body: (inout Value) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}
