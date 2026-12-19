import Foundation
import XCTest
@testable import Neiro

/// 多账号注册表、AuthSession 直切、旧数据单向迁移与本地隔离存储单元测试。
@MainActor
final class MultiAccountIsolationTests: XCTestCase {
    private var tempBase: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("NeiroMultiAccountTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempBase, withIntermediateDirectories: true)
        suiteName = "com.neiro.tests.multiaccount.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDownWithError() throws {
        if let suiteName {
            defaults?.removePersistentDomain(forName: suiteName)
        }
        if let tempBase {
            try? FileManager.default.removeItem(at: tempBase)
        }
        try super.tearDownWithError()
    }

    // MARK: - Test Doubles

    private final class InMemoryMultiKeychain: AuthKeychain, AccountTokenKeychain {
        var legacyToken: String?
        var tokensByKey: [String: String] = [:]

        func saveToken(_ token: String) throws {
            legacyToken = token
        }

        func readToken() throws -> String {
            guard let legacyToken else { throw KeychainError.missing }
            return legacyToken
        }

        func deleteToken() throws {
            legacyToken = nil
        }

        func saveToken(_ token: String, forAccountKey accountKey: String) throws {
            tokensByKey[accountKey] = token
        }

        func readToken(forAccountKey accountKey: String) throws -> String {
            guard let token = tokensByKey[accountKey] else { throw KeychainError.missing }
            return token
        }

        func deleteToken(forAccountKey accountKey: String) throws {
            tokensByKey.removeValue(forKey: accountKey)
        }

        func hasLegacyToken() -> Bool {
            legacyToken != nil
        }
    }

    @MainActor
    private final class MockAuthAPI: AuthSessionAPI {
        let client: APIClient
        var nextLoginHandler: ((String, String) async throws -> EndpointBoundResponse<LoginResponse>)?
        var nextMeHandler: (() async throws -> EndpointBoundResponse<AuthMeResponse>)?

        init() {
            let policy = EndpointRoutingPolicy()
            self.client = APIClient(policy: policy)
        }

        func loginWithEndpoint(name: String, password: String) async throws -> EndpointBoundResponse<LoginResponse> {
            guard let nextLoginHandler else { throw AsmrAPIError.unauthorized }
            return try await nextLoginHandler(name, password)
        }

        func getCurrentUserWithEndpoint() async throws -> EndpointBoundResponse<AuthMeResponse> {
            guard let nextMeHandler else { throw AsmrAPIError.unauthorized }
            return try await nextMeHandler()
        }
    }

    private func makeUser(name: String) -> AccountUser {
        AccountUser(loggedIn: true, name: name, email: nil, group: "user", recommenderUuid: nil)
    }

    private func makeLoginResponse(name: String, token: String) throws -> EndpointBoundResponse<LoginResponse> {
        let data = Data(#"{"token":"\#(token)","user":{"name":"\#(name)","loggedIn":true}}"#.utf8)
        let resp = try JSONDecoder().decode(LoginResponse.self, from: data)
        return EndpointBoundResponse(value: resp, endpoint: EndpointID.official.endpoint)
    }

    private func makeAuthMeResponse(name: String) throws -> EndpointBoundResponse<AuthMeResponse> {
        let data = Data(#"{"auth":true,"user":{"name":"\#(name)","loggedIn":true}}"#.utf8)
        let resp = try JSONDecoder().decode(AuthMeResponse.self, from: data)
        return EndpointBoundResponse(value: resp, endpoint: EndpointID.official.endpoint)
    }

    // MARK: - 1. Registry 排序、更新与删号保留本地数据

    func testRegistryOrderingAndRemovalPreservesOrderAndStats() throws {
        let registryURL = AccountStorageScope.registryURL(base: tempBase)!
        let store = AccountRegistryStore(fileURL: registryURL)

        let keyA = store.upsertAndActivate(user: makeUser(name: "Alice"))!
        let keyB = store.upsertAndActivate(user: makeUser(name: "Bob"))!
        let keyC = store.upsertAndActivate(user: makeUser(name: "Carol"))!

        XCTAssertEqual(store.accounts.map(\.accountKey), [keyA, keyB, keyC])
        XCTAssertEqual(store.activeAccountKey, keyC)

        store.updateStats(forAccountKey: keyB, listeningSeconds: 9_000, ownedPlaylistCount: 4)
        store.moveAccounts(fromOffsets: IndexSet(integer: 2), toOffset: 0)

        let reloaded = AccountRegistryStore(fileURL: registryURL)
        XCTAssertEqual(reloaded.accounts.map(\.accountKey), [keyC, keyA, keyB])
        XCTAssertEqual(reloaded.accounts.last?.ownedPlaylistCount, 4)
        XCTAssertEqual(reloaded.accounts.last?.totalListeningSeconds, 9_000)

        // 创建 Bob 的隔离文件，验证移除注册表后本地统计文件仍保留以待重登恢复
        let bobDir = AccountStorageScope.scopeDirectory(forAccountKey: keyB, base: tempBase)!
        try FileManager.default.createDirectory(at: bobDir, withIntermediateDirectories: true)
        let bobBookmarkFile = bobDir.appendingPathComponent(AccountStorageScope.bookmarksFileName)
        try Data("{\"version\":1,\"items\":[]}".utf8).write(to: bobBookmarkFile)

        reloaded.removeAccount(accountKey: keyB)
        XCTAssertEqual(reloaded.accounts.map(\.accountKey), [keyC, keyA])
        XCTAssertTrue(FileManager.default.fileExists(atPath: bobBookmarkFile.path))
    }

    // MARK: - 2. AuthSession 添加直切、失败保留原会话与访客切换

    func testLoginAddingAccountSwitchesImmediatelyAndPreservesSessionOnFailure() async throws {
        let api = MockAuthAPI()
        let keychain = InMemoryMultiKeychain()
        let registryURL = AccountStorageScope.registryURL(base: tempBase)!
        let registry = AccountRegistryStore(fileURL: registryURL)
        let auth = AuthSession(
            api: api,
            keychain: keychain,
            registry: registry,
            accountKeychain: keychain,
            legacyBaseDirectory: tempBase,
            legacyDefaults: defaults
        )

        api.nextLoginHandler = { name, _ in
            try self.makeLoginResponse(name: name, token: "token-alice")
        }
        await auth.login(name: "Alice", password: "pw")
        XCTAssertEqual(auth.state, .authenticated)
        XCTAssertEqual(auth.user?.name, "Alice")

        // 添加账号时输错密码：返回失败且原 Alice 会话不被破坏
        api.nextLoginHandler = { _, _ in
            throw AsmrAPIError.unauthorized
        }
        let failed = await auth.loginAddingAccount(name: "Bob", password: "wrong")
        XCTAssertFalse(failed.success)
        XCTAssertEqual(auth.state, .authenticated)
        XCTAssertEqual(auth.user?.name, "Alice")

        // 添加账号登录成功：立即顺势切换为 Bob
        api.nextLoginHandler = { name, _ in
            try self.makeLoginResponse(name: name, token: "token-bob")
        }
        let added = await auth.loginAddingAccount(name: "Bob", password: "good")
        XCTAssertTrue(added.success)
        XCTAssertEqual(auth.state, .authenticated)
        XCTAssertEqual(auth.user?.name, "Bob")
        XCTAssertEqual(auth.storageAccountKey, AccountStorageScope.accountKey(forUserName: "Bob"))

        api.nextMeHandler = {
            try self.makeAuthMeResponse(name: "Alice")
        }
        let keyA = AccountStorageScope.accountKey(forUserName: "Alice")!
        let switched = auth.switchAccount(to: keyA)
        XCTAssertTrue(switched)
        XCTAssertEqual(auth.user?.name, "Alice")

        // 退出当前账号到访客态：不删除已保存账号或凭据
        auth.logoutToGuest()
        XCTAssertEqual(auth.state, .loggedOut)
        XCTAssertNil(auth.storageAccountKey)
        XCTAssertEqual(registry.accounts.count, 2)
        XCTAssertEqual(try keychain.readToken(forAccountKey: keyA), "token-alice")

        // 移除当前活跃的 Bob 后：移除凭据且状态转为访客，不再保留在列表中
        let keyB = AccountStorageScope.accountKey(forUserName: "Bob")!
        XCTAssertTrue(auth.switchAccount(to: keyB))
        auth.removeSavedAccount(keyB)
        XCTAssertEqual(auth.state, .loggedOut)
        XCTAssertEqual(registry.accounts.map(\.accountKey), [keyA])
        XCTAssertThrowsError(try keychain.readToken(forAccountKey: keyB))
    }

    // MARK: - 3. 各存储账号级物理隔离 + 屏蔽规则全局共享 + 单向迁移

    func testPhysicalIsolationAcrossBookmarksMetadataFootprintsStandbyAndDatabase() async throws {
        let aliceKey = AccountStorageScope.accountKey(forUserName: "Alice")!
        let bobKey = AccountStorageScope.accountKey(forUserName: "Bob")!

        let bookmarkStore = SoundBookmarkStore(
            directory: AccountStorageScope.bookmarksDirectory(forAccountKey: aliceKey, base: tempBase)
        )
        let bmA = SoundBookmark(
            workID: 101, sourceID: "RJ101", workTitle: "A-Work",
            circleName: "CircleA", trackHash: "101/1", trackTitle: "TrackA",
            trackDuration: 120, startMs: 1000, endMs: 5000,
            category: .earCleaning, note: "Alice note", createdAt: Date()
        )
        XCTAssertTrue(bookmarkStore.add(bmA))
        XCTAssertEqual(bookmarkStore.bookmarks.count, 1)

        bookmarkStore.switchDirectory(AccountStorageScope.bookmarksDirectory(forAccountKey: bobKey, base: tempBase))
        XCTAssertEqual(bookmarkStore.bookmarks.count, 0)

        bookmarkStore.switchDirectory(AccountStorageScope.bookmarksDirectory(forAccountKey: aliceKey, base: tempBase))
        XCTAssertEqual(bookmarkStore.bookmarks.count, 1)
        XCTAssertEqual(bookmarkStore.bookmarks.first?.note, "Alice note")

        let aliceBootstrap = PlaybackContainerBootstrap.make(
            url: AccountStorageScope.playbackStoreURL(forAccountKey: aliceKey, base: tempBase)
        )
        let bobBootstrap = PlaybackContainerBootstrap.make(
            url: AccountStorageScope.playbackStoreURL(forAccountKey: bobKey, base: tempBase)
        )
        let persistence = PlaybackPersistenceStore(container: aliceBootstrap.container)
        let trackRef = PlaybackTrackRef(
            workID: 777, trackHash: "777/1", trackTitle: "T1",
            workTitle: "W1", circleName: "C1", sourceID: "RJ777",
            artworkURL: "", queueIndex: 0, queueCount: 1, completed: false
        )
        await persistence.apply(.sessionStart(
            workID: 777, track: trackRef, sessionID: "sess-a",
            startedAt: Date(), statisticalDay: "2026-12-05",
            initialTrackCount: 1, revision: 1
        ))
        await persistence.apply(.sessionTick(sessionID: "sess-a", deltaSeconds: 3600, revision: 2, at: Date()))
        let aliceSec = await persistence.totalListeningSeconds()
        XCTAssertEqual(aliceSec, 3600, accuracy: 0.1)

        await persistence.switchContainer(bobBootstrap.container, failureReason: nil)
        let bobSec = await persistence.totalListeningSeconds()
        XCTAssertEqual(bobSec, 0, accuracy: 0.1)

        // BlocklistStore 保持全局共享，不按账号隔离
        let blocklist = BlocklistStore(defaults: defaults)
        try blocklist.addManual(kind: .work, text: "999")
        let blockedWork = try Work(id: 999, title: "BlockedWork", sourceId: "RJ999")
        XCTAssertTrue(blocklist.isBlocked(blockedWork))
    }

    func testLegacyMigrationMovesFilesOnceToFirstAccount() throws {
        let legacyBookmarksDir = tempBase.appendingPathComponent("NeiroBookmarks", isDirectory: true)
        let legacyMetaDir = tempBase.appendingPathComponent("NeiroWorkMetadata", isDirectory: true)
        let legacyDiscoveryDir = tempBase.appendingPathComponent("NeiroDiscovery", isDirectory: true)
        try FileManager.default.createDirectory(at: legacyBookmarksDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: legacyMetaDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: legacyDiscoveryDir, withIntermediateDirectories: true)

        try Data("bookmarks-v1".utf8).write(to: legacyBookmarksDir.appendingPathComponent("sound_bookmarks_v1.json"))
        try Data("meta-v1".utf8).write(to: legacyMetaDir.appendingPathComponent("work_metadata_v1.jsonl"))
        try Data("footprints-v1".utf8).write(to: legacyDiscoveryDir.appendingPathComponent("discovery_footprints.json"))
        try Data("standby-v3".utf8).write(to: tempBase.appendingPathComponent("neiro_standby_queue_v3.json"))

        let aliceKey = AccountStorageScope.accountKey(forUserName: "Alice")!
        AccountStorageScope.migrateLegacyStorageIfNeeded(toAccountKey: aliceKey, base: tempBase, defaults: defaults)

        let aliceScope = AccountStorageScope.scopeDirectory(forAccountKey: aliceKey, base: tempBase)!
        XCTAssertTrue(FileManager.default.fileExists(atPath: aliceScope.appendingPathComponent("sound_bookmarks_v1.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: aliceScope.appendingPathComponent("work_metadata_v1.jsonl").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: aliceScope.appendingPathComponent("discovery_footprints.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: aliceScope.appendingPathComponent("neiro_standby_queue_v3.json").path))
        XCTAssertTrue(AccountStorageScope.isLegacyStorageMigrated(defaults: defaults))
    }

    func testSummaryFormattingMatchesExpectedPrecision() {
        XCTAssertEqual(AccountSummaryFormatter.formattedHours(fromSeconds: nil), "0")
        XCTAssertEqual(AccountSummaryFormatter.formattedHours(fromSeconds: 90), "0")
        XCTAssertEqual(AccountSummaryFormatter.formattedHours(fromSeconds: 3600), "1")
        XCTAssertEqual(AccountSummaryFormatter.formattedHours(fromSeconds: 9000), "2.5")
    }

    func testFirstAccountClaimsGuestParkedDataEvenIfEmptyStoreAlreadyExists() async throws {
        // 构造根目录遗留数据库与侧车文件，并先迁入 guest/ 以模拟未登录升级场景。
        let legacyDBURL = tempBase.appendingPathComponent("default.store", isDirectory: false)
        var legacyBootstrap: PlaybackContainerBootstrap? = PlaybackContainerBootstrap.make(url: legacyDBURL)
        let legacyPersistence = PlaybackPersistenceStore(container: legacyBootstrap?.container)
        let trackRef = PlaybackTrackRef(
            workID: 501, trackHash: "501/1", trackTitle: "Track 1",
            workTitle: "Legacy Work", circleName: "Legacy Circle", sourceID: "RJ501",
            artworkURL: "", queueIndex: 0, queueCount: 1, completed: true
        )
        await legacyPersistence.apply(.sessionStart(
            workID: 501, track: trackRef, sessionID: "legacy-sess-1",
            startedAt: Date(), statisticalDay: "2026-12-05",
            initialTrackCount: 1, revision: 1
        ))
        await legacyPersistence.apply(.sessionTick(sessionID: "legacy-sess-1", deltaSeconds: 7200, revision: 2, at: Date()))
        let legacyTotal = await legacyPersistence.totalListeningSeconds()
        XCTAssertEqual(legacyTotal, 7200, accuracy: 0.1)
        await legacyPersistence.switchContainer(nil, failureReason: nil)
        legacyBootstrap = nil

        let legacyBookmarksDir = tempBase.appendingPathComponent("NeiroBookmarks", isDirectory: true)
        try FileManager.default.createDirectory(at: legacyBookmarksDir, withIntermediateDirectories: true)
        try Data("{\"v\":1}".utf8).write(to: legacyBookmarksDir.appendingPathComponent("sound_bookmarks_v1.json"))

        AccountStorageScope.migrateLegacyStorageIfNeeded(toAccountKey: nil, base: tempBase, defaults: defaults)
        XCTAssertTrue(AccountStorageScope.isLegacyStorageMigrated(defaults: defaults))

        // 为首个登录账号预置空库，验证认领不会被已有空库阻断。
        let aliceKey = AccountStorageScope.accountKey(forUserName: "Alice")!
        let aliceDBURL = AccountStorageScope.playbackStoreURL(forAccountKey: aliceKey, base: tempBase)!
        var emptyAliceBootstrap: PlaybackContainerBootstrap? = PlaybackContainerBootstrap.make(url: aliceDBURL)
        let emptyAliceStore = PlaybackPersistenceStore(container: emptyAliceBootstrap?.container)
        let emptyAliceHasRecords = await emptyAliceStore.hasAnyRecords()
        XCTAssertFalse(emptyAliceHasRecords)
        await emptyAliceStore.switchContainer(nil, failureReason: nil)
        emptyAliceBootstrap = nil

        // 验证 Alice 完整认领历史记录与侧车文件，后续账号 Bob 保持空白。
        let claimedAlice = AccountStorageScope.claimLegacyOrGuestStorageForFirstAccountIfNeeded(
            toAccountKey: aliceKey, base: tempBase, defaults: defaults
        )
        XCTAssertTrue(claimedAlice)
        XCTAssertTrue(AccountStorageScope.hasFirstAccountClaimedLegacyStorage(defaults: defaults))

        let restoredAliceBootstrap = PlaybackContainerBootstrap.make(url: aliceDBURL)
        let restoredAliceStore = PlaybackPersistenceStore(container: restoredAliceBootstrap.container)
        let restoredHasRecords = await restoredAliceStore.hasAnyRecords()
        let restoredTotal = await restoredAliceStore.totalListeningSeconds()
        XCTAssertTrue(restoredHasRecords)
        XCTAssertEqual(restoredTotal, 7200, accuracy: 0.1)
        let aliceScope = AccountStorageScope.scopeDirectory(forAccountKey: aliceKey, base: tempBase)!
        XCTAssertTrue(FileManager.default.fileExists(atPath: aliceScope.appendingPathComponent("sound_bookmarks_v1.json").path))

        let bobKey = AccountStorageScope.accountKey(forUserName: "Bob")!
        XCTAssertFalse(AccountStorageScope.claimLegacyOrGuestStorageForFirstAccountIfNeeded(
            toAccountKey: bobKey, base: tempBase, defaults: defaults
        ))
    }

    func testClaimLegacyDoesNotOverwriteExistingNonEmptyAccountDatabase() async throws {
        let aliceKey = AccountStorageScope.accountKey(forUserName: "Alice")!
        let aliceDBURL = AccountStorageScope.playbackStoreURL(forAccountKey: aliceKey, base: tempBase)!
        let aliceBootstrap = PlaybackContainerBootstrap.make(url: aliceDBURL)
        let aliceStore = PlaybackPersistenceStore(container: aliceBootstrap.container)
        let trackA = PlaybackTrackRef(
            workID: 601, trackHash: "601/1", trackTitle: "TA",
            workTitle: "WA", circleName: "CA", sourceID: "RJ601",
            artworkURL: "", queueIndex: 0, queueCount: 1, completed: false
        )
        await aliceStore.apply(.sessionStart(
            workID: 601, track: trackA, sessionID: "alice-sess",
            startedAt: Date(), statisticalDay: "2026-12-05",
            initialTrackCount: 1, revision: 1
        ))
        await aliceStore.apply(.sessionTick(sessionID: "alice-sess", deltaSeconds: 1200, revision: 2, at: Date()))
        await aliceStore.switchContainer(nil, failureReason: nil)

        let guestDBURL = AccountStorageScope.playbackStoreURL(forAccountKey: nil, base: tempBase)!
        let guestBootstrap = PlaybackContainerBootstrap.make(url: guestDBURL)
        let guestStore = PlaybackPersistenceStore(container: guestBootstrap.container)
        let trackG = PlaybackTrackRef(
            workID: 602, trackHash: "602/1", trackTitle: "TG",
            workTitle: "WG", circleName: "CG", sourceID: "RJ602",
            artworkURL: "", queueIndex: 0, queueCount: 1, completed: false
        )
        await guestStore.apply(.sessionStart(
            workID: 602, track: trackG, sessionID: "guest-sess",
            startedAt: Date(), statisticalDay: "2026-12-05",
            initialTrackCount: 1, revision: 1
        ))
        await guestStore.apply(.sessionTick(sessionID: "guest-sess", deltaSeconds: 5000, revision: 2, at: Date()))
        await guestStore.switchContainer(nil, failureReason: nil)

        let didClaim = AccountStorageScope.claimLegacyOrGuestStorageForFirstAccountIfNeeded(
            toAccountKey: aliceKey, base: tempBase, defaults: defaults
        )
        XCTAssertFalse(didClaim)
        XCTAssertTrue(AccountStorageScope.hasFirstAccountClaimedLegacyStorage(defaults: defaults))

        let verifyBootstrap = PlaybackContainerBootstrap.make(url: aliceDBURL)
        let verifyStore = PlaybackPersistenceStore(container: verifyBootstrap.container)
        let verifyTotal = await verifyStore.totalListeningSeconds()
        XCTAssertEqual(verifyTotal, 1200, accuracy: 0.1)
    }

    func testAccountSwitchClearsCheckpointGateReloadsSamePathMetadataAndPreservesLegacyDefaults() async throws {
        let aliceKey = AccountStorageScope.accountKey(forUserName: "Alice")!
        let bobKey = AccountStorageScope.accountKey(forUserName: "Bob")!

        // 1. PlaybackPersistenceStore.switchContainer 必须清空 checkpointLatestRevision 与 checkpointKeyTombstone
        let aliceBootstrap = PlaybackContainerBootstrap.make(
            url: AccountStorageScope.playbackStoreURL(forAccountKey: aliceKey, base: tempBase)
        )
        let bobBootstrap = PlaybackContainerBootstrap.make(
            url: AccountStorageScope.playbackStoreURL(forAccountKey: bobKey, base: tempBase)
        )
        let persistence = PlaybackPersistenceStore(container: aliceBootstrap.container)
        let snapA = PlaybackCheckpointSnapshot(
            workID: 808, trackHash: "808/1", trackTitle: "Track 1",
            position: 42, duration: 120, queueIndex: 0, revision: 10, capturedAt: Date()
        )
        let statusA = await persistence.applyCheckpointWrite(snapshot: snapA)
        XCTAssertEqual(statusA, .applied)

        await persistence.switchContainer(bobBootstrap.container, failureReason: nil)
        let snapB = PlaybackCheckpointSnapshot(
            workID: 808, trackHash: "808/1", trackTitle: "Track 1",
            position: 15, duration: 120, queueIndex: 0, revision: 1, capturedAt: Date()
        )
        let statusB = await persistence.applyCheckpointWrite(snapshot: snapB)
        XCTAssertEqual(statusB, .applied)

        // 2. WorkMetadataSnapshotStore.switchDirectory 在同路径文件更新后必须重新载入
        let metaDir = AccountStorageScope.workMetadataDirectory(forAccountKey: aliceKey, base: tempBase)!
        let metaStore = WorkMetadataSnapshotStore(directory: metaDir)
        XCTAssertEqual(metaStore.count, 0)

        let seedStore = WorkMetadataSnapshotStore(directory: tempBase.appendingPathComponent("SeedMeta", isDirectory: true))
        let sampleWork = Work.seedPlaceholder(
            id: 919,
            title: "Seeded Work",
            sourceId: "RJ919",
            vas: [Va(id: "1", name: "VA1")],
            tags: [Tag(id: 1, name: "ASMR")]
        )
        XCTAssertTrue(seedStore.record(mainSiteWork: sampleWork))
        let seededFile = tempBase.appendingPathComponent("SeedMeta/work_metadata_v1.jsonl")
        let targetFile = metaDir.appendingPathComponent("work_metadata_v1.jsonl")
        try? FileManager.default.removeItem(at: targetFile)
        try FileManager.default.copyItem(at: seededFile, to: targetFile)

        metaStore.switchDirectory(metaDir)
        XCTAssertNotNil(metaStore.metadata(forWorkID: 919))

        // 3. StandbyQueueStore(enableLegacyFallback: false) 保存与清理不得删除共享 UserDefaults 旧键
        defaults.set(Data("legacy".utf8), forKey: StandbyQueueStore.queueKey)
        let isolatedStandby = StandbyQueueStore(
            directory: AccountStorageScope.standbyDirectory(forAccountKey: bobKey, base: tempBase)!,
            defaults: defaults,
            enableLegacyFallback: false
        )
        let snapshot = StandbyQueueSnapshot(
            tracks: [StandbyTrackSnapshot(
                id: "t1", title: "Track", streamUrl: nil, artist: nil,
                album: nil, artworkUrl: nil, duration: 100, workId: 1,
                sourceId: "RJ1", hash: "1/1"
            )],
            currentIndex: 0,
            position: 10
        )
        try isolatedStandby.save(snapshot)
        XCTAssertNotNil(defaults.data(forKey: StandbyQueueStore.queueKey))
        try isolatedStandby.clear()
        XCTAssertNotNil(defaults.data(forKey: StandbyQueueStore.queueKey))
    }

    func testRestoreSessionDoesNotResurrectDeletedAccountOnMismatchedMeUser() async throws {
        let api = MockAuthAPI()
        let keychain = InMemoryMultiKeychain()
        let registryURL = AccountStorageScope.registryURL(base: tempBase)!
        let registry = AccountRegistryStore(fileURL: registryURL)
        let auth = AuthSession(
            api: api,
            keychain: keychain,
            registry: registry,
            accountKeychain: keychain,
            legacyBaseDirectory: tempBase,
            legacyDefaults: defaults
        )

        api.nextLoginHandler = { name, _ in
            try self.makeLoginResponse(name: name, token: "token-\(name.lowercased())")
        }
        await auth.login(name: "PrimaryUser", password: "pw")
        _ = await auth.loginAddingAccount(name: "DeletedUser", password: "pw")
        let primaryKey = AccountStorageScope.accountKey(forUserName: "PrimaryUser")!
        let deletedKey = AccountStorageScope.accountKey(forUserName: "DeletedUser")!
        XCTAssertTrue(auth.switchAccount(to: primaryKey))
        auth.removeSavedAccount(deletedKey)
        XCTAssertEqual(registry.accounts.map(\.accountKey), [primaryKey])

        // 模拟远端意外返回已删除用户名 DeletedUser 时：绝不能将其重新写入注册表，也不得破坏 PrimaryUser 凭据
        api.nextMeHandler = {
            try self.makeAuthMeResponse(name: "DeletedUser")
        }
        await auth.restoreSession()
        XCTAssertEqual(registry.accounts.map(\.accountKey), [primaryKey])
        XCTAssertEqual(registry.activeAccountKey, primaryKey)
        XCTAssertEqual(try keychain.readToken(forAccountKey: primaryKey), "token-primaryuser")
        XCTAssertEqual(auth.state, .restoring)

        // 当官方端点恢复返回正确账户 PrimaryUser 时，直接恢复已认证态
        api.nextMeHandler = {
            try self.makeAuthMeResponse(name: "PrimaryUser")
        }
        await auth.restoreSession()
        XCTAssertEqual(registry.accounts.map(\.accountKey), [primaryKey])
        XCTAssertEqual(registry.activeAccountKey, primaryKey)
        XCTAssertEqual(auth.state, .authenticated)
        XCTAssertEqual(auth.user?.name, "PrimaryUser")
    }
}
