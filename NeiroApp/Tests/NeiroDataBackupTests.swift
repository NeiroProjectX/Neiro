import XCTest
import SwiftData
import CryptoKit
@testable import Neiro

/// .neiro 备份恢复、强类型偏好序列化、V1 清单兼容与墓碑绕过还原测试。
@MainActor
final class NeiroDataBackupTests: XCTestCase {

    private func makeIsolatedDefaults() -> (suiteName: String, defaults: UserDefaults) {
        let suiteName = "neiro.backup.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return (suiteName, defaults)
    }

    private func makeInMemoryContainer() throws -> ModelContainer {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        return try ModelContainer(
            for: PlaybackCheckpoint.self,
            WorkPlaybackHistory.self,
            ListeningSession.self,
            PrivacyTombstone.self,
            configurations: config
        )
    }

    // MARK: - 强类型偏好往返与纯数字字符串保护

    func testTypedPreferenceRoundTripPreservesTypesAndNumericStrings() throws {
        let (srcSuite, srcDefaults) = makeIsolatedDefaults()
        let (dstSuite, dstDefaults) = makeIsolatedDefaults()
        defer {
            srcDefaults.removePersistentDomain(forName: srcSuite)
            dstDefaults.removePersistentDomain(forName: dstSuite)
        }

        // 写入真实设置键：Bool、Int64、自定义 RGB、纯数字字符串及语言外观
        srcDefaults.set(false, forKey: "neiro.relatedWorks.showSimilar")
        srcDefaults.set(true, forKey: "neiro.relatedWorks.showCircle")
        srcDefaults.set(false, forKey: "neiro.resumePrompt.askOnEnterWork")
        srcDefaults.set(Int64(4_000_000_000), forKey: AudioCacheSettings.capacityKey)
        srcDefaults.set(7, forKey: AudioCacheSettings.retentionKey)
        srcDefaults.set("dark", forKey: AppearanceSettings.modeKey)
        srcDefaults.set("dawn", forKey: AppearanceSettings.accentKey)
        srcDefaults.set(0x112233, forKey: AppearanceSettings.customRGBKey)
        srcDefaults.set(false, forKey: AppearanceSettings.pipFollowsAppearanceKey)
        srcDefaults.set(0x161D29, forKey: AppearanceSettings.pipBackgroundRGBKey)
        srcDefaults.set(0xF2DFB4, forKey: AppearanceSettings.pipTextRGBKey)
        srcDefaults.set("123456,ABCDEF", forKey: AppearanceSettings.savedColorSwatchesKey)
        srcDefaults.set("ja", forKey: LanguagePreference.storageKey)
        srcDefaults.set("123456", forKey: "neiro.privacy.disguiseTitle")
        srcDefaults.set("007", forKey: "neiro.privacy.disguiseArtist")

        let collected = NeiroDataBackupService.collectPreferences(from: srcDefaults)
        let encoded = try JSONEncoder().encode(collected.typed)
        let decoded = try JSONDecoder().decode([String: BackupPreferenceValue].self, from: encoded)

        let restoredCount = NeiroDataBackupService.applyRestoredPreferences(
            typed: decoded,
            legacy: [:],
            to: dstDefaults
        )
        XCTAssertEqual(restoredCount, decoded.count)

        let related = RelatedWorksDisplaySettings(defaults: dstDefaults)
        XCTAssertFalse(related.showSimilarWorks)
        XCTAssertTrue(related.showCircleWorks)

        let resume = ResumePromptSettings(defaults: dstDefaults)
        XCTAssertFalse(resume.askOnEnterWork)

        let cache = AudioCacheSettings(defaults: dstDefaults)
        XCTAssertEqual(cache.capacity.bytes, 4_000_000_000)
        XCTAssertEqual(cache.retention, .days(7))

        let appearance = AppearanceSettings(defaults: dstDefaults)
        XCTAssertEqual(appearance.mode, .dark)
        XCTAssertEqual(appearance.accent, .dawn)
        XCTAssertEqual(appearance.customRGB, 0x112233)
        XCTAssertFalse(appearance.pipFollowsAppearance)
        XCTAssertEqual(appearance.pipBackgroundRGB, 0x161D29)
        XCTAssertEqual(appearance.pipTextRGB, 0xF2DFB4)
        XCTAssertEqual(appearance.savedColorSwatches, [0x123456, 0xABCDEF])

        let language = LanguagePreference(defaults: dstDefaults)
        XCTAssertEqual(language.choice, .japanese)

        // 纯数字伪装标题/艺术家必须保持 String 类型与前导零
        XCTAssertEqual(dstDefaults.object(forKey: "neiro.privacy.disguiseTitle") as? String, "123456")
        XCTAssertEqual(dstDefaults.object(forKey: "neiro.privacy.disguiseArtist") as? String, "007")
    }

    func testLegacyStringPreferencesDoNotCorruptNumericStringsOrBools() {
        let (dstSuite, dstDefaults) = makeIsolatedDefaults()
        defer { dstDefaults.removePersistentDomain(forName: dstSuite) }

        let legacy: [String: String] = [
            "neiro.privacy.disguiseTitle": "00123",
            "neiro.privacy.disguiseAlbum": "2026",
            "neiro.relatedWorks.showSimilar": "0",
            "neiro.resumePrompt.askOnEnterWork": "1"
        ]

        let count = NeiroDataBackupService.applyRestoredPreferences(
            typed: nil,
            legacy: legacy,
            to: dstDefaults
        )
        XCTAssertEqual(count, legacy.count)
        XCTAssertEqual(dstDefaults.object(forKey: "neiro.privacy.disguiseTitle") as? String, "00123")
        XCTAssertEqual(dstDefaults.object(forKey: "neiro.privacy.disguiseAlbum") as? String, "2026")
        XCTAssertFalse(RelatedWorksDisplaySettings(defaults: dstDefaults).showSimilarWorks)
        XCTAssertTrue(ResumePromptSettings(defaults: dstDefaults).askOnEnterWork)
    }

    // MARK: - V1 清单兼容与解压/校验保护

    func testV1ManifestDecodesWithMissingCheckpointCount() throws {
        let v1JSON = """
        {
            "version": 1,
            "appVersion": "0.8.0",
            "createdAt": "2025-10-01T12:00:00Z",
            "bookmarkCount": 3,
            "sessionCount": 12,
            "historyCount": 5,
            "hasCustomCover": false,
            "checksumSHA256": "abc123"
        }
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let manifest = try decoder.decode(NeiroBackupManifest.self, from: Data(v1JSON.utf8))
        XCTAssertEqual(manifest.version, 1)
        XCTAssertEqual(manifest.bookmarkCount, 3)
        XCTAssertEqual(manifest.checkpointCount, 0)
    }

    func testDecompressZlibRejectsOversizedPayload() throws {
        let bigZeros = Data(repeating: 0, count: 128 * 1024)
        let compressed = try (bigZeros as NSData).compressed(using: .zlib) as Data
        XCTAssertThrowsError(try NeiroDataBackupService.decompressZlib(compressed, maxBytes: 1024)) { error in
            guard case NeiroBackupError.dataCorrupted = error else {
                XCTFail("期望抛出 dataCorrupted，实际为 \(error)")
                return
            }
        }
    }

    func testExtractTopLevelJSONPayloadMatchesEncodedSHA256() throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]

        let payload = NeiroBackupPayload(
            bookmarks: [],
            sessions: [],
            histories: [],
            checkpoints: [],
            audioEffectsData: nil,
            blocklistData: nil,
            footprints: nil,
            customCoverJPEGData: nil,
            preferences: ["neiro.privacy.disguiseTitle": "12345"],
            typedPreferences: ["neiro.privacy.disguiseTitle": .string("12345")]
        )
        let payloadData = try encoder.encode(payload)
        let expectedHash = SHA256.hash(data: payloadData).compactMap { String(format: "%02x", $0) }.joined()

        let manifest = NeiroBackupManifest(
            version: 2,
            bookmarkCount: 0,
            sessionCount: 0,
            historyCount: 0,
            checkpointCount: 0,
            hasCustomCover: false,
            checksumSHA256: expectedHash
        )
        let envelopeData = try encoder.encode(NeiroBackupEnvelope(manifest: manifest, payload: payload))
        let extracted = try XCTUnwrap(NeiroDataBackupService.extractTopLevelJSONValue(named: "payload", from: envelopeData))
        let extractedHash = SHA256.hash(data: extracted).compactMap { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(extractedHash, expectedHash)
    }

    // MARK: - 绕过墓碑的批量还原与精确计数

    func testRestoreBypassesTombstonesAndPreservesLargerHistoryTotals() async throws {
        let container = try makeInMemoryContainer()
        let store = PlaybackPersistenceStore(container: container)

        // 先执行一次高版本全局清理，写入三层全局墓碑
        let clearResult = await store.clearAllData(revision: 999_999)
        XCTAssertNil(clearResult.diagnostics)

        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

        // 1. 历史还原（绕过全局墓碑）
        let historySnap = PlaybackHistorySnapshot(
            workID: 1001,
            trackHash: "1001/1",
            trackTitle: "Track 1",
            position: 42,
            duration: 300,
            playedAt: baseDate,
            workTitle: "Work 1001",
            circleName: "Circle A",
            sourceID: "RJ01001001",
            queueIndex: 0,
            queueCount: 3,
            completed: false,
            totalListenSeconds: 600,
            playCount: 4
        )
        let restoredHistories = await store.applyRestoredHistorySnapshots([
            PlaybackPersistenceStore.RestoredHistoryItem(snapshot: historySnap, at: baseDate)
        ])
        XCTAssertEqual(restoredHistories, 1)

        // 再次用更小累计值还原同一作品，不得覆盖已有更大的累计时长与次数
        let smallerSnap = PlaybackHistorySnapshot(
            workID: 1001,
            trackHash: "1001/1",
            trackTitle: "Track 1",
            position: 10,
            duration: 300,
            playedAt: baseDate.addingTimeInterval(-60),
            workTitle: "Old Title",
            circleName: "Circle A",
            sourceID: "RJ01001001",
            queueIndex: 0,
            queueCount: 3,
            completed: false,
            totalListenSeconds: 120,
            playCount: 1
        )
        _ = await store.applyRestoredHistorySnapshots([
            PlaybackPersistenceStore.RestoredHistoryItem(snapshot: smallerSnap, at: baseDate.addingTimeInterval(-60))
        ])
        let rawHistory = await store.fetchHistory(workID: 1001)
        let fetchedHistory = try XCTUnwrap(rawHistory)
        XCTAssertEqual(fetchedHistory.totalListenSeconds, 600, accuracy: 0.01)
        XCTAssertEqual(fetchedHistory.playCount, 4)
        XCTAssertEqual(fetchedHistory.workTitle, "Work 1001")

        // 2. 会话批量还原（revision=1 < 全局墓碑 999_999，仍须成功且重复不虚报计数）
        let sessionRecord = BackupSessionRecord(
            sessionID: "restore-session-1",
            workID: 1001,
            trackHash: "1001/1",
            trackTitle: "Track 1",
            startedAt: baseDate,
            endedAt: baseDate.addingTimeInterval(300),
            listenSeconds: 300,
            isClosed: true,
            revision: 1,
            createdAt: baseDate,
            updatedAt: baseDate.addingTimeInterval(300),
            workTitle: "Work 1001",
            circleName: "Circle A",
            sourceID: "RJ01001001",
            lastActiveAt: baseDate.addingTimeInterval(300),
            trackCount: 1,
            completed: true,
            statisticalDay: "2023-11-14",
            artworkURL: ""
        )
        let restoredSessions1 = await store.applyRestoredSessions([sessionRecord])
        XCTAssertEqual(restoredSessions1, 1)
        let restoredSessions2 = await store.applyRestoredSessions([sessionRecord])
        XCTAssertEqual(restoredSessions2, 0, "重复会话不得虚报恢复计数")
        let fetchedSession = await store.fetchSession(sessionID: "restore-session-1")
        XCTAssertNotNil(fetchedSession)

        // 3. 断点批量还原（revision=1 < 全局墓碑 999_999，仍须成功）
        let checkpointRecord = BackupCheckpointRecord(
            workID: 1001,
            trackHash: "1001/1",
            trackTitle: "Track 1",
            position: 88.5,
            duration: 300,
            queueIndex: 1,
            revision: 1
        )
        let restoredCheckpoints = await store.applyRestoredCheckpoints([checkpointRecord])
        XCTAssertEqual(restoredCheckpoints, 1)
        let fetchedCheckpoints = await store.fetchRecentCheckpoints(limit: 10)
        XCTAssertEqual(fetchedCheckpoints.count, 1)
        XCTAssertEqual(fetchedCheckpoints.first?.position ?? 0, 88.5, accuracy: 0.01)
    }

    // MARK: - 清理瘦身与批量写入验证

    func testClearAllPrunesSupersededPerWorkAndPerSessionTombstones() async throws {
        let container = try makeInMemoryContainer()
        let store = PlaybackPersistenceStore(container: container)
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

        let track = PlaybackTrackRef(workID: 42, trackHash: "42/1", trackTitle: "T1")
        _ = await store.applyCompound(CompoundPersistenceOperation(
            history: .delta(workID: 42, deltaSeconds: 10, deltaPlays: 1, track: track, revision: 1, at: baseDate),
            session: .start(workID: 42, track: track, sessionID: "s-42", startedAt: baseDate,
                            statisticalDay: "2023-11-14", initialTrackCount: 1, revision: 1)
        ))
        _ = await store.deleteListeningSession(sessionID: "s-42", revision: 10)
        _ = await store.clearWorkData(workID: 99, revision: 20)

        // 全量清理 revision=100 应回收 revision <= 100 的逐作品与逐会话墓碑
        let result = await store.clearAllData(revision: 100)
        XCTAssertNil(result.diagnostics)

        let ctx = ModelContext(container)
        let remaining = try ctx.fetch(FetchDescriptor<PrivacyTombstone>())
        let remainingKeys = Set(remaining.map(\.key))
        XCTAssertEqual(remainingKeys, ["history:global", "session:global", "checkpoint:global"])
    }

    func testTickCoalescesCheckpointWriteIntoSingleCompoundCommit() async throws {
        let container = try makeInMemoryContainer()
        let store = PlaybackPersistenceStore(container: container)
        let cpStore = PlaybackCheckpointStore(container: container, writer: store)
        let coordinator = PlaybackPersistenceCoordinator(store: store, checkpointStore: cpStore)
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

        let startSnap = PlaybackPlayerSnapshot(
            generation: 1, workID: 77, trackID: "77/1", trackHash: "77/1", trackTitle: "Track",
            isActuallyPlaying: true, position: 5, duration: 200,
            monotonicUptimeMs: 0, wallDate: baseDate
        )
        _ = await coordinator.apply(.started(startSnap))

        let tickSnap = PlaybackPlayerSnapshot(
            generation: 1, workID: 77, trackID: "77/1", trackHash: "77/1", trackTitle: "Track",
            isActuallyPlaying: true, position: 25, duration: 200,
            monotonicUptimeMs: 20_000, wallDate: baseDate.addingTimeInterval(20)
        )
        let tickOutcome = await coordinator.apply(.tick(tickSnap))
        XCTAssertTrue(tickOutcome.isAllStoresSuccessful)
        XCTAssertEqual(tickOutcome.checkpointApplied, true)

        let cp = await cpStore.fetch(workID: 77, trackHash: "77/1")
        XCTAssertEqual(cp?.position ?? 0, 25, accuracy: 0.01)
    }

    func testSoundBookmarkStoreMergeRestoredPersistsOnce() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("NeiroBookmarkMergeTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        var writeCount = 0
        let store = SoundBookmarkStore(directory: dir) { data, url in
            writeCount += 1
            try data.write(to: url, options: .atomic)
        }

        let b1 = SoundBookmark(workID: 1, trackHash: "1/1", startMs: 10_000)
        let b2 = SoundBookmark(workID: 1, trackHash: "1/1", startMs: 30_000)
        let restored = store.mergeRestored([b1, b1, b2])
        XCTAssertEqual(restored, 2)
        XCTAssertEqual(writeCount, 1, "批量恢复应仅落盘一次")
        XCTAssertEqual(store.bookmarks.count, 2)
    }

    func testWorkMetadataSnapshotStoreClearsOnNotificationWhenObserving() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("NeiroMetadataObserverTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = WorkMetadataSnapshotStore(directory: dir, observeClearNotifications: true)
        let json: [String: Any] = [
            "id": 888,
            "title": "Test Work",
            "tags": [["id": 1, "name": "耳かき"]]
        ]
        let work = try JSONDecoder().decode(Work.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertTrue(store.record(mainSiteWork: work))
        XCTAssertEqual(store.count, 1)

        NotificationCenter.default.post(name: WorkMetadataSnapshotStore.clearedNotification, object: nil, userInfo: nil)
        XCTAssertEqual(store.count, 0)
    }

    func testWipeAllDataForBackupRestoreClearsRecordsAndAllowsFreshRestore() async throws {
        let container = try makeInMemoryContainer()
        let store = PlaybackPersistenceStore(container: container)

        // 先写入旧记录并触发一次全局清理写入墓碑。
        let oldSnap = PlaybackHistorySnapshot(
            workID: 901,
            trackHash: "901/1",
            trackTitle: "Old Track",
            position: 10,
            duration: 100,
            playedAt: Date(timeIntervalSince1970: 1_700_000_000),
            workTitle: "Old Work",
            circleName: "Old Circle",
            sourceID: "RJ901",
            queueIndex: 0,
            queueCount: 1,
            completed: false,
            totalListenSeconds: 600,
            playCount: 1
        )
        _ = await store.applyRestoredHistorySnapshots([
            PlaybackPersistenceStore.RestoredHistoryItem(snapshot: oldSnap, at: oldSnap.playedAt)
        ])
        _ = await store.clearAllData(revision: 50)

        // 重新导入备份前的旧记录后再执行 wipeAllDataForBackupRestore，确保旧数据与旧墓碑均被清零。
        _ = await store.applyRestoredHistorySnapshots([
            PlaybackPersistenceStore.RestoredHistoryItem(snapshot: oldSnap, at: oldSnap.playedAt)
        ])
        let hasBeforeWipe = await store.hasAnyRecords()
        XCTAssertTrue(hasBeforeWipe)

        await store.wipeAllDataForBackupRestore()
        let hasAfterWipe = await store.hasAnyRecords()
        XCTAssertFalse(hasAfterWipe)

        // 覆盖后写入的新备份与新增播放均可正常落盘（不被旧墓碑拦截）。
        let trackRef = PlaybackTrackRef(
            workID: 902, trackHash: "902/1", trackTitle: "Fresh Track",
            workTitle: "Fresh Work", circleName: "Fresh Circle", sourceID: "RJ902",
            artworkURL: "", queueIndex: 0, queueCount: 1, completed: false
        )
        await store.apply(.sessionStart(
            workID: 902, track: trackRef, sessionID: "fresh-sess-1",
            startedAt: Date(timeIntervalSince1970: 1_700_001_000),
            statisticalDay: "2026-12-05",
            initialTrackCount: 1, revision: 1
        ))
        await store.apply(.sessionTick(sessionID: "fresh-sess-1", deltaSeconds: 300, revision: 2, at: Date(timeIntervalSince1970: 1_700_001_300)))
        let hasAfterRestore = await store.hasAnyRecords()
        let totalAfterRestore = await store.totalListeningSeconds()
        XCTAssertTrue(hasAfterRestore)
        XCTAssertEqual(totalAfterRestore, 300, accuracy: 0.1)
    }

    @MainActor
    func testScopedWorkMetadataAndStandbyQueueBackupRoundTrip() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("neiro-backup-scope-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let meta = WorkTasteMetadata(
            workID: 123456,
            sourceID: "RJ123456",
            title: "Taste Test",
            circleName: "CircleA",
            tags: [WorkTagItem(id: 1, name: "掏耳")],
            vas: [WorkVaItem(id: "va1", name: "VA1")],
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        WorkMetadataSnapshotStore.writeMetadataRecords([meta], toDirectory: tempDir, overwriteExisting: true)
        let readMeta = WorkMetadataSnapshotStore.readMetadataRecords(inDirectory: tempDir)
        XCTAssertEqual(readMeta.count, 1)
        XCTAssertEqual(readMeta.first?.workID, 123456)

        let snap = StandbyQueueSnapshot(
            tracks: [
                StandbyTrackSnapshot(
                    id: "123456-1",
                    title: "track1.mp3",
                    streamUrl: "https://api.asmr.one/api/media/stream/123456/1",
                    artist: "CircleA",
                    album: "Taste Test",
                    artworkUrl: nil,
                    duration: 120,
                    workId: 123456,
                    sourceId: "RJ123456",
                    hash: "123456/1"
                )
            ],
            currentIndex: 0,
            position: 35,
            queueIsComplete: true
        )
        StandbyQueueStore.writeSnapshot(snap, toDirectory: tempDir, overwriteExisting: true)
        let readSnap = StandbyQueueStore.readSnapshot(inDirectory: tempDir)
        XCTAssertEqual(readSnap?.currentIndex, 0)
        XCTAssertEqual(readSnap?.tracks.first?.workId, 123456)

        let scoped = BackupScopedStorage(
            scopeKey: "official_account_x",
            bookmarks: [],
            sessions: [],
            histories: [],
            workMetadata: readMeta,
            standbyQueue: readSnap
        )
        let payload = NeiroBackupPayload(
            bookmarks: [],
            sessions: [],
            histories: [],
            customCoverJPEGData: nil,
            preferences: [:],
            scopedStorages: [scoped],
            activeScopeKey: "official_account_x",
            workMetadata: readMeta,
            standbyQueue: readSnap
        )
        let encoded = try JSONEncoder().encode(payload)
        let decoded = try JSONDecoder().decode(NeiroBackupPayload.self, from: encoded)
        XCTAssertEqual(decoded.activeScopeKey, "official_account_x")
        XCTAssertEqual(decoded.scopedStorages?.first?.workMetadata?.first?.workID, 123456)
        XCTAssertEqual(decoded.scopedStorages?.first?.standbyQueue?.tracks.first?.workId, 123456)
    }

    func testSelfHostedVirtualWorkIDEligibleForBackupAndNormalizedServerKey() {
        let serverID = UUID()
        let selfHostedScope = "selfhosted_\(serverID.uuidString)"
        XCTAssertTrue(
            NeiroDataBackupService.isBackupEligiblePersistenceRecord(
                workID: -987654,
                trackHash: "sh|\(serverID.uuidString)|42/0",
                scopeKey: selfHostedScope
            )
        )
        XCTAssertFalse(
            NeiroDataBackupService.isBackupEligiblePersistenceRecord(
                workID: -987654,
                trackHash: "local/42",
                scopeKey: selfHostedScope
            )
        )
        XCTAssertFalse(
            NeiroDataBackupService.isBackupEligiblePersistenceRecord(
                workID: -987654,
                trackHash: "ext|track",
                scopeKey: AccountStorageScope.guestFolderName
            )
        )
        XCTAssertEqual(
            SelfHostedServerStore.normalizedServerMatchKey("HTTPS://Example.COM:443/api/"),
            SelfHostedServerStore.normalizedServerMatchKey("https://example.com/api")
        )
    }
}
