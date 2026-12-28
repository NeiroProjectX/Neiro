import XCTest
@testable import Neiro

@MainActor
final class ExternalPersonalLibraryTests: XCTestCase {

    private func makeIsolatedStore() -> (store: ExternalPersonalLibraryStore, rootURL: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("neiro-ext-lib-tests-\(UUID().uuidString)", isDirectory: true)
        let extDir = root.appendingPathComponent("external", isDirectory: true)
        let shBase = root.appendingPathComponent("selfhosted", isDirectory: true)
        let store = ExternalPersonalLibraryStore(externalDirectoryURL: extDir, selfHostedBaseURL: shBase)
        return (store, root)
    }

    private func makeWebWork(providerID: String = ExternalSourceID.jasmrProvider, rawKey: String = "RJ01742132", title: String = "测试章节作品") throws -> Work {
        let mount = SourceMountIdentity(
            providerID: providerID,
            instanceID: "",
            rawWorkKey: rawKey,
            catalogRJ: "RJ01742132",
            sourcePageURL: URL(string: "https://www.jasmr.net/rj01742132/"),
            coverURL: nil,
            displayTitle: title,
            sourceBadge: "JASMR"
        )
        return try Work(
            id: LocalExternalWebWorkRecord.virtualWorkID(for: mount.identityKey),
            title: title,
            sourceId: "RJ01742132",
            sourceUrl: mount.sourcePageURL?.absoluteString,
            sourceMount: mount
        )
    }

    func testTwoLetterCodesForAllRegisteredExternalSources() {
        XCTAssertEqual(ExternalSourceID.twoLetterCode(for: ExternalSourceID.jasmrProvider), "JM")
        XCTAssertEqual(ExternalSourceID.twoLetterCode(for: ExternalSourceID.hentaiAsmrProvider), "HA")
        XCTAssertEqual(ExternalSourceID.twoLetterCode(for: ExternalSourceID.asmr18FansProvider), "AF")
        XCTAssertEqual(ExternalSourceID.twoLetterCode(for: ExternalSourceID.japaneseAsmrProvider), "JA")
        XCTAssertEqual(ExternalSourceID.twoLetterCode(for: ExternalSourceID.asmrHentaiProvider), "AH")
        XCTAssertEqual(ExternalSourceID.twoLetterCode(for: ExternalSourceID.alistMoon), "MN")
        XCTAssertEqual(ExternalSourceID.twoLetterCode(for: ExternalSourceID.alistGay), "AG")
        XCTAssertEqual(ExternalSourceID.twoLetterCode(for: ExternalSourceID.alistRainyAsmr), "RA")
        XCTAssertTrue(ExternalSourceID.isDirectoryProvider(providerID: ExternalSourceID.alistProvider))
        XCTAssertFalse(ExternalSourceID.isDirectoryProvider(providerID: ExternalSourceID.jasmrProvider))
    }

    func testWebWorkFavouriteProgressAndRemovedPlaceholder() throws {
        let (store, root) = makeIsolatedStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let work = try makeWebWork()
        XCTAssertFalse(store.isWebWorkFavourite(work))

        store.toggleWebWorkFavourite(work)
        XCTAssertTrue(store.isWebWorkFavourite(work))
        XCTAssertEqual(store.favouriteWebWorks().count, 1)

        store.setWebWorkProgress(.listening, for: work)
        XCTAssertEqual(store.webWorkProgress(work), .listening)
        XCTAssertEqual(store.progressWebWorks(for: .listening).count, 1)

        // 模拟 CF 盾后续或 DLsite 元数据补全不覆盖源站归属与标题
        guard let identityKey = work.sourceMount?.identityKey else {
            return XCTFail("Expected sourceMount identityKey")
        }
        store.applyDLsiteEnrichment(
            identityKey: identityKey,
            coverURLString: "https://media.dlsite.com/rj01742132.jpg",
            title: "DLsite Canonical Title",
            circleName: "かずたまそふと",
            voiceActors: ["涼花みなせ"],
            genres: ["耳舐め"],
            rating: 4.8,
            durationSeconds: 3600,
            ageLabel: "R18",
            releaseDate: "2026-01-01"
        )
        let enriched = store.webWorkRecord(for: identityKey)
        XCTAssertEqual(enriched?.title, "测试章节作品")
        XCTAssertEqual(enriched?.coverURLString, "https://media.dlsite.com/rj01742132.jpg")
        XCTAssertEqual(enriched?.circleName, "かずたまそふと")

        // 原站删除标记应保留本地记录直到用户主动清除
        store.markWebWorkRemoved(identityKey: identityKey)
        XCTAssertEqual(store.webWorkRecord(for: identityKey)?.isSourceRemoved, true)
        XCTAssertEqual(store.favouriteWebWorks().count, 1)

        // 持久化重启还原校验
        let reloaded = ExternalPersonalLibraryStore(
            externalDirectoryURL: root.appendingPathComponent("external", isDirectory: true),
            selfHostedBaseURL: root.appendingPathComponent("selfhosted", isDirectory: true)
        )
        XCTAssertEqual(reloaded.webWorkRecord(for: identityKey)?.isSourceRemoved, true)
        XCTAssertEqual(reloaded.webWorkRecord(for: identityKey)?.twoLetterCode, "JM")
    }

    func testFileTreeScopeIsolationBetweenExternalAndSelfHostedServers() throws {
        let (store, root) = makeIsolatedStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let serverA = UUID()
        let serverB = UUID()
        let trackA = try TrackNode(type: .audio, title: "01_耳かき.mp3", hash: "hash-a", size: 2048, duration: 180)
        let trackB = try TrackNode(type: .audio, title: "02_囁き.flac", hash: "hash-b", size: 4096, duration: 240)

        store.toggleFileTreeTrackFavourite(
            scope: .external,
            providerID: ExternalSourceID.alistProvider,
            instanceID: ExternalSourceID.alistGayInstance,
            twoLetterCode: "AG",
            directoryPath: "folder/sub",
            rawWorkKey: "/folder/sub",
            node: trackA
        )
        store.setFileTreeTrackProgress(
            scope: .selfHosted(serverA),
            providerID: "selfhosted",
            instanceID: AccountStorageScope.selfHostedAccountKey(serverID: serverA),
            twoLetterCode: "自建",
            directoryPath: "A目录",
            rawWorkKey: "/A",
            node: trackA,
            progress: .listening
        )
        store.toggleFileTreeTrackFavourite(
            scope: .selfHosted(serverB),
            providerID: "selfhosted",
            instanceID: AccountStorageScope.selfHostedAccountKey(serverID: serverB),
            twoLetterCode: "自建",
            directoryPath: "B目录",
            rawWorkKey: "/B",
            node: trackB
        )

        XCTAssertEqual(store.favouriteFileTreeTracks(scope: .external).count, 1)
        XCTAssertEqual(store.favouriteFileTreeTracks(scope: .selfHosted(serverA)).count, 0)
        XCTAssertEqual(store.progressFileTreeTracks(scope: .selfHosted(serverA), for: .listening).count, 1)
        XCTAssertEqual(store.favouriteFileTreeTracks(scope: .selfHosted(serverB)).count, 1)
        XCTAssertEqual(store.progressFileTreeTracks(scope: .selfHosted(serverB), for: .listening).count, 0)

        // 自建目录快照导出与恢复不串库
        guard let dirA = AccountStorageScope.scopeDirectory(
            forAccountKey: ExternalLibraryScope.selfHosted(serverA).scopeKey,
            base: root.appendingPathComponent("selfhosted", isDirectory: true)
        ) else {
            return XCTFail("Missing dirA")
        }
        let snapA = ExternalPersonalLibraryStore.readSelfHostedSnapshot(inDirectory: dirA)
        XCTAssertEqual(snapA.fileTreeTracks.count, 1)
        XCTAssertEqual(snapA.fileTreeTracks.first?.trackTitle, "01_耳かき")
        XCTAssertEqual(snapA.fileTreeTracks.first?.fileExt, "mp3")
    }

    func testExternalStatsAggregationExcludesTasteRadarAndAggregatesBySite() throws {
        let (store, root) = makeIsolatedStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let mountJM = SourceMountIdentity(
            providerID: ExternalSourceID.jasmrProvider,
            instanceID: "",
            rawWorkKey: "RJ0111",
            catalogRJ: "RJ0111",
            sourcePageURL: nil,
            coverURL: nil,
            displayTitle: "Work JM",
            sourceBadge: "JM"
        )
        let mountAG = SourceMountIdentity(
            providerID: ExternalSourceID.alistProvider,
            instanceID: ExternalSourceID.alistGayInstance,
            rawWorkKey: "/dir",
            catalogRJ: nil,
            sourcePageURL: nil,
            coverURL: nil,
            displayTitle: "Dir AG",
            sourceBadge: "AG"
        )
        let externalRoute = AudioMediaRoute.external(
            ExternalMediaRoute(
                headers: [:],
                userAgent: "Neiro",
                supportsByteRangeCache: true,
                supportsAudioEffects: true,
                requiresPerPlaybackResolution: false
            )
        )
        let t1 = AudioTrack(
            id: "jm-1",
            title: "t1",
            streamUrl: "https://example.com/1.mp3",
            album: "Work JM",
            hash: "jm-1",
            sourceMount: mountJM,
            mediaRoute: externalRoute
        )
        let t2 = AudioTrack(
            id: "ag-1",
            title: "t2",
            streamUrl: "https://example.com/2.mp3",
            album: "Dir AG",
            hash: "ag-1",
            sourceMount: mountAG,
            mediaRoute: externalRoute,
            isFromDirectoryTree: true
        )

        let now = Date()
        store.recordExternalListeningDelta(seconds: 600, track: t1, isNewTrackPlay: true, at: now)
        store.recordExternalListeningDelta(seconds: 300, track: t2, isNewTrackPlay: true, at: now)

        // 低于 2 分钟（120s）的短时试听不入账统计投影
        let mountHA = SourceMountIdentity(
            providerID: ExternalSourceID.hentaiAsmrProvider,
            instanceID: "",
            rawWorkKey: "RJ0999",
            catalogRJ: "RJ0999",
            sourcePageURL: nil,
            coverURL: nil,
            displayTitle: "Work HA",
            sourceBadge: "HA"
        )
        let tShort = AudioTrack(
            id: "ha-1",
            title: "short.mp3",
            streamUrl: "https://example.com/short.mp3",
            album: "Work HA",
            hash: "ha-1",
            sourceMount: mountHA,
            mediaRoute: externalRoute
        )
        store.recordExternalListeningDelta(seconds: 119, track: tShort, isNewTrackPlay: true, at: now)

        let slice = store.externalStatsSlice(daysBack: 7, referenceDate: now)
        XCTAssertEqual(slice.seconds, 900, accuracy: 0.1)
        XCTAssertEqual(slice.itemCount, 2)
        XCTAssertEqual(slice.trackPlays, 2)
        XCTAssertEqual(slice.activeDays, 1)
        XCTAssertEqual(slice.bySite.first?.code, "JM")
        XCTAssertEqual(slice.bySite.last?.code, "AG")
        XCTAssertFalse(slice.bySite.contains { $0.code == "HA" })

        // 续听越过 120s 后立即纳入统计
        store.recordExternalListeningDelta(seconds: 2, track: tShort, isNewTrackPlay: false, at: now.addingTimeInterval(2))
        let sliceAfterPromotion = store.externalStatsSlice(daysBack: 7, referenceDate: now)
        XCTAssertEqual(sliceAfterPromotion.seconds, 1021, accuracy: 0.1)
        XCTAssertEqual(sliceAfterPromotion.itemCount, 3)
        XCTAssertEqual(sliceAfterPromotion.trackPlays, 3)
        XCTAssertEqual(sliceAfterPromotion.bySite.last?.code, "HA")

        // 多分轨网页作品（带 sourceTrackRef）应按作品归一统计 itemCount，不因切轨翻倍
        let webProvider = ExternalSourceID.asmr18FansProvider
        let multiMount = SourceMountIdentity(
            providerID: webProvider,
            instanceID: "default",
            rawWorkKey: "post:777",
            catalogRJ: "RJ0777000",
            sourcePageURL: URL(string: "https://asmr18.fans/allages/rj0777000/"),
            coverURL: nil,
            displayTitle: "Multi Track Web",
            sourceBadge: "A1"
        )
        let multiRoute = AudioMediaRoute.external(.init(
            headers: [:],
            userAgent: "Neiro",
            supportsByteRangeCache: false,
            supportsAudioEffects: false,
            requiresPerPlaybackResolution: true,
            kind: .hls
        ))
        let multiDescriptor = ExternalSourceDescriptor(
            providerID: webProvider,
            instanceID: "default",
            displayName: "ASMR18Fans",
            badgeName: "A1",
            baseURL: URL(string: "https://asmr18.fans/")!,
            capabilities: .readOnlyExternal
        )
        let multiWorkRef = SourceWorkRef(descriptor: multiDescriptor, rawWorkKey: "post:777")
        let multiRef1 = SourceTrackRef(
            work: multiWorkRef,
            rawTrackKey: "post:777/media:hls.asmr18.fans/t1.m3u8"
        )
        let multiRef2 = SourceTrackRef(
            work: multiWorkRef,
            rawTrackKey: "post:777/media:hls.asmr18.fans/t2.m3u8"
        )
        let multiTrack1 = AudioTrack(
            id: "a1-1", title: "Track 1", streamUrl: nil, album: "Multi Track Web",
            hash: multiRef1.rawTrackKey, sourceMount: multiMount, mediaRoute: multiRoute, sourceTrackRef: multiRef1
        )
        let multiTrack2 = AudioTrack(
            id: "a1-2", title: "Track 2", streamUrl: nil, album: "Multi Track Web",
            hash: multiRef2.rawTrackKey, sourceMount: multiMount, mediaRoute: multiRoute, sourceTrackRef: multiRef2
        )
        store.recordExternalListeningDelta(seconds: 150, track: multiTrack1, isNewTrackPlay: true, at: now.addingTimeInterval(20))
        store.recordExternalListeningDelta(seconds: 150, track: multiTrack2, isNewTrackPlay: true, at: now.addingTimeInterval(180))
        let sliceMultiWeb = store.externalStatsSlice(daysBack: 7, referenceDate: now)
        XCTAssertEqual(sliceMultiWeb.itemCount, 4)
        XCTAssertEqual(sliceMultiWeb.trackPlays, 5)
    }

    func testExternalLibraryBackupSnapshotRoundTrip() throws {
        let (store, root) = makeIsolatedStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let work = try makeWebWork()
        store.toggleWebWorkFavourite(work)
        let pl = store.createPlaylist(title: "外源精选", scope: .external)
        if let key = work.sourceMount?.identityKey {
            store.addEntry(.webWork(identityKey: key), toPlaylist: pl.id, scope: .external)
        }
        let snapshot = store.exportExternalSnapshot()

        let (restoredStore, root2) = makeIsolatedStore()
        defer { try? FileManager.default.removeItem(at: root2) }
        restoredStore.restoreExternalSnapshot(snapshot, overwriteExisting: true)

        XCTAssertEqual(restoredStore.favouriteWebWorks().count, 1)
        XCTAssertEqual(restoredStore.playlists(for: .external).count, 1)
        XCTAssertEqual(restoredStore.playlists(for: .external).first?.title, "外源精选")
        XCTAssertEqual(restoredStore.playlists(for: .external).first?.entries.count, 1)
    }

    func testUnmarkedWorkRetainedWhileInPlaylistAndPrunedWhenRemoved() throws {
        let (store, root) = makeIsolatedStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let work = try makeWebWork(rawKey: "RJ01999", title: "仅入歌单作品")
        let key = try XCTUnwrap(work.sourceMount?.identityKey)
        store.ensureWebWorkPersisted(work)
        let pl = store.createPlaylist(title: "纯歌单", scope: .external)
        let entryKind = LocalPersonalPlaylistEntry.Kind.webWork(identityKey: key)
        store.addEntry(entryKind, toPlaylist: pl.id, scope: .external)

        // 重新从磁盘加载应仍能解析该歌单内的作品快照，不能因未收藏/未打标而丢失
        let reloaded = ExternalPersonalLibraryStore(
            externalDirectoryURL: root.appendingPathComponent("external", isDirectory: true),
            selfHostedBaseURL: root.appendingPathComponent("selfhosted", isDirectory: true)
        )
        XCTAssertEqual(reloaded.webWorkRecord(for: key)?.title, "仅入歌单作品")

        // 从最后一个歌单移出且仍无收藏/进度/播放时应自动清理
        let entryKey = LocalPersonalPlaylistEntry(kind: entryKind, addedAt: Date()).stableKey
        reloaded.removeEntry(stableKey: entryKey, fromPlaylist: pl.id, scope: .external)
        XCTAssertNil(reloaded.webWorkRecord(for: key))

        // 验证备份快照重放也能完整保留「仅加入歌单、无收藏/进度」的记录
        let work2 = try makeWebWork(rawKey: "RJ01888", title: "备份歌单保留作品")
        let key2 = try XCTUnwrap(work2.sourceMount?.identityKey)
        reloaded.ensureWebWorkPersisted(work2)
        let pl2 = reloaded.createPlaylist(title: "导出歌单", scope: .external)
        reloaded.addEntry(.webWork(identityKey: key2), toPlaylist: pl2.id, scope: .external)
        let backupSnap = reloaded.exportExternalSnapshot()

        let (restoredStore, root2) = makeIsolatedStore()
        defer { try? FileManager.default.removeItem(at: root2) }
        restoredStore.restoreExternalSnapshot(backupSnap, overwriteExisting: false)
        XCTAssertEqual(restoredStore.webWorkRecord(for: key2)?.title, "备份歌单保留作品")
    }

    func testRemovedClearAndPlaylistDescriptionAndSessionDeletion() throws {
        let (store, root) = makeIsolatedStore()
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. 验证原站已移除标记与重新加载后的自动撤销
        let work = try makeWebWork(rawKey: "RJ01777777", title: "暂时404恢复测试")
        let webKey = try XCTUnwrap(work.sourceMount?.identityKey)
        store.ensureWebWorkPersisted(work)
        store.markWebWorkRemoved(identityKey: webKey)
        XCTAssertEqual(store.webWorkRecord(for: webKey)?.isSourceRemoved, true)
        store.clearWebWorkRemoved(identityKey: webKey, updatedWork: work)
        XCTAssertEqual(store.webWorkRecord(for: webKey)?.isSourceRemoved, false)

        let node = try TrackNode(
            type: .audio,
            title: "track01.mp3",
            hash: "track01.mp3",
            sourceTrackMount: SourceTrackMount(rawTrackKey: "/dir/track01.mp3")
        )
        store.toggleFileTreeTrackFavourite(
            scope: .external,
            providerID: ExternalSourceID.alistProvider,
            instanceID: ExternalSourceID.alistRainyAsmrInstance,
            twoLetterCode: "RA",
            directoryPath: "dir",
            rawWorkKey: "/dir",
            node: node,
            artworkURLString: "https://example.com/art.jpg"
        )
        let trackKey = store.trackIdentityKey(
            scope: .external,
            providerID: ExternalSourceID.alistProvider,
            instanceID: ExternalSourceID.alistRainyAsmrInstance,
            rawWorkKey: "/dir",
            rawTrackKey: "/dir/track01.mp3"
        )
        XCTAssertEqual(store.trackRecord(scope: .external, identityKey: trackKey)?.artworkURLString, "https://example.com/art.jpg")
        store.markFileTreeTrackRemoved(scope: .external, trackIdentityKey: trackKey)
        XCTAssertEqual(store.trackRecord(scope: .external, identityKey: trackKey)?.isSourceRemoved, true)
        store.clearFileTreeTrackRemoved(scope: .external, trackIdentityKey: trackKey)
        XCTAssertEqual(store.trackRecord(scope: .external, identityKey: trackKey)?.isSourceRemoved, false)

        // 2. 验证歌单描述创建、更新及快照兼容解码
        let pl = store.createPlaylist(title: "哄睡合集", description: "每晚随机单曲循环", scope: .external)
        XCTAssertEqual(pl.description, "每晚随机单曲循环")
        store.updatePlaylist(id: pl.id, title: "精选哄睡", description: "更新后的简介", scope: .external)
        XCTAssertEqual(store.playlists(for: .external).first?.title, "精选哄睡")
        XCTAssertEqual(store.playlists(for: .external).first?.description, "更新后的简介")

        // 3. 验证单轨会话累计与时间线删除同步扣减日统计
        let mountRA = SourceMountIdentity(
            providerID: ExternalSourceID.alistProvider,
            instanceID: ExternalSourceID.alistRainyAsmrInstance,
            rawWorkKey: "/dir",
            catalogRJ: nil,
            sourcePageURL: nil,
            coverURL: nil,
            displayTitle: "dir",
            sourceBadge: "Rainy"
        )
        let track = AudioTrack(
            id: "ra-1",
            title: "track01.mp3",
            streamUrl: "https://example.com/track01.mp3",
            album: "dir",
            hash: "/dir/track01.mp3",
            sourceMount: mountRA,
            mediaRoute: .external(ExternalMediaRoute(
                headers: [:], userAgent: "UA",
                supportsByteRangeCache: true, supportsAudioEffects: true,
                requiresPerPlaybackResolution: false
            )),
            isFromDirectoryTree: true
        )
        let now = Date()
        let dayKey = ExternalPersonalLibraryStore.dayKey(for: now)
        store.recordExternalListeningDelta(seconds: 120, track: track, isNewTrackPlay: true, at: now)
        let sessions = store.externalSessions(forDayKey: dayKey)
        XCTAssertEqual(sessions.count, 1)
        XCTAssertEqual(sessions.first?.twoLetterCode, "RA")

        store.deleteExternalSessions(ids: sessions.map(\.id), dayKey: dayKey)
        XCTAssertTrue(store.externalSessions(forDayKey: dayKey).isEmpty)
        XCTAssertNil(store.externalDailyStats[dayKey])

        // 4. 验证跨小时追加会话与超过15分钟恢复播放时的统计门槛与删除精度
        let tHour1 = Date(timeIntervalSince1970: 1_766_577_600)
        let tHour2 = tHour1.addingTimeInterval(3_600)
        let tResume = tHour2.addingTimeInterval(1_200)
        let sameDay = ExternalPersonalLibraryStore.dayKey(for: tHour1)
        store.recordExternalListeningDelta(seconds: 60, track: track, isNewTrackPlay: true, at: tHour1)
        store.recordExternalListeningDelta(seconds: 70, track: track, isNewTrackPlay: false, at: tHour1.addingTimeInterval(120))
        store.recordExternalListeningDelta(seconds: 140, track: track, isNewTrackPlay: true, at: tResume)
        let multiSessions = store.externalProjectedSessions(forDayKey: sameDay)
        XCTAssertEqual(multiSessions.count, 2)
        XCTAssertNotNil(store.externalDailyStats[sameDay])
        store.deleteExternalSessions(ids: multiSessions.map(\.id), dayKey: sameDay)
        XCTAssertNil(store.externalDailyStats[sameDay])

        // 5. 验证自建目录曲目与常规自建编目曲目的封面兜底区分
        let dirTrack = AudioTrack(
            id: "sh-dir-1",
            title: "250729.mp3",
            streamUrl: "https://sh.example.com/api/media/stream/1",
            mediaRoute: .selfHosted(headers: [:]),
            isFromDirectoryTree: true
        )
        XCTAssertNotNil(ExternalFallbackArtwork.image(for: dirTrack))

        // 6. 验证旧版不含 dailySessions 字段的快照 JSON 无损解码
        let legacyJSON = #"{"version":1,"webWorks":[],"fileTreeTracks":[],"playlists":[],"dailyStats":[]}"#
        let decoded = try JSONDecoder().decode(ExternalPersonalLibrarySnapshot.self, from: Data(legacyJSON.utf8))
        XCTAssertTrue(decoded.dailySessions.isEmpty)

        // 7. 验证「继续收听」移除记录仅清理续播断点而不影响收藏/歌单/统计，全清统计保留收藏与歌单
        let favWork = try makeWebWork(rawKey: "RJ01666666", title: "收藏保留续播清理测试")
        let favKey = try XCTUnwrap(favWork.sourceMount?.identityKey)
        store.toggleWebWorkFavourite(favWork)
        store.recordExternalListeningDelta(seconds: 180, track: track, isNewTrackPlay: true, at: now)
        store.recordExternalWebPlayback(
            work: favWork,
            trackKey: "track-1",
            trackTitle: "Track 1",
            position: 42,
            duration: 300,
            completed: false
        )
        XCTAssertEqual(store.continueListeningWebWorks(limit: 5).contains { $0.identityKey == favKey }, true)
        store.clearWebWorkContinueListening(identityKey: favKey)
        XCTAssertEqual(store.continueListeningWebWorks(limit: 5).contains { $0.identityKey == favKey }, false)
        XCTAssertTrue(store.isWebWorkFavourite(favWork))
        XCTAssertGreaterThan(store.totalExternalListeningSeconds, 0)

        store.clearAllExternalListeningData()
        XCTAssertEqual(store.totalExternalListeningSeconds, 0, accuracy: 0.01)
        XCTAssertTrue(store.isWebWorkFavourite(favWork))
        XCTAssertEqual(store.playlists(for: .external).count, 1)

        // 8. 验证不足 5 秒试听或临近结尾不写入继续收听，统一按时间混排切片分页（最新单曲不被 200 部网页作品挤到末页）
        let shortWork = try makeWebWork(rawKey: "RJ01555555", title: "短时试听不入继续收听")
        store.recordExternalWebPlayback(work: shortWork, trackKey: "t0", trackTitle: "t0", position: 3.5, duration: 300, completed: false)
        XCTAssertFalse(store.continueListeningWebWorks(limit: 10).contains { $0.identityKey == shortWork.sourceMount?.identityKey })

        store.recordExternalWebPlayback(work: shortWork, trackKey: "t0", trackTitle: "t0", position: 295, duration: 300, completed: false)
        XCTAssertFalse(store.continueListeningWebWorks(limit: 10).contains { $0.identityKey == shortWork.sourceMount?.identityKey })

        let baseTime = Date(timeIntervalSince1970: 1_766_577_600)
        var oldWebPairs: [(LocalExternalWebWorkRecord, Date)] = []
        for idx in 0..<25 {
            let w = try makeWebWork(rawKey: "RJ09\(1000 + idx)", title: "旧网页作品\(idx)")
            let idKey = try XCTUnwrap(w.sourceMount?.identityKey)
            let rec = LocalExternalWebWorkRecord(
                identityKey: idKey,
                providerID: ExternalSourceID.jasmrProvider,
                instanceID: "",
                rawWorkKey: "RJ09\(1000 + idx)",
                sourceBadge: "JM",
                catalogRJ: "RJ09\(1000 + idx)",
                sourcePageURLString: nil,
                coverURLString: nil,
                title: "旧网页作品\(idx)",
                circleName: "",
                voiceActors: [],
                genres: [],
                rating: nil,
                durationSeconds: nil,
                ageLabel: nil,
                releaseDate: nil,
                isAdultContent: false,
                progress: .marked,
                isFavourite: true,
                markedAt: baseTime.addingTimeInterval(Double(idx) * 10),
                updatedAt: baseTime.addingTimeInterval(Double(idx) * 10),
                lastPlayedAt: nil,
                lastTrackKey: nil,
                lastTrackTitle: nil,
                lastPosition: nil,
                lastDuration: nil,
                isSourceRemoved: false
            )
            oldWebPairs.append((rec, rec.markedAt ?? rec.updatedAt))
        }
        let freshTrack = LocalFileTreeTrackRecord(
            trackIdentityKey: "ext|alist|asmr.gay|/dir|fresh.mp3",
            scopeKey: "external",
            providerID: ExternalSourceID.alistProvider,
            instanceID: ExternalSourceID.alistGayInstance,
            twoLetterCode: "AG",
            directoryPath: "/dir",
            rawWorkKey: "/dir",
            rawTrackKey: "fresh.mp3",
            trackTitle: "刚收藏的目录单曲",
            fileExt: "mp3",
            fileSize: 1024,
            durationSeconds: 300,
            progress: .marked,
            isFavourite: true,
            markedAt: baseTime.addingTimeInterval(5_000),
            updatedAt: baseTime.addingTimeInterval(5_000),
            lastPlayedAt: nil,
            lastPosition: nil,
            lastDuration: nil,
            isSourceRemoved: false,
            selfHostedWorkID: nil,
            selfHostedTrackHash: nil,
            mediaStreamUrl: nil,
            artworkURLString: nil
        )
        let tracksOnly = [freshTrack] + Array(repeating: freshTrack, count: 24)
        let page1 = LibrarySingleKindSlice.slice(tracksOnly, page: 1, pageSize: 20)
        XCTAssertEqual(page1.totalCount, 25)
        XCTAssertEqual(page1.totalPages, 2)
        XCTAssertEqual(page1.items.count, 20)

        let page2 = LibrarySingleKindSlice.slice(tracksOnly, page: 2, pageSize: 20)
        XCTAssertEqual(page2.items.count, 5)
        XCTAssertTrue(oldWebPairs.count == 25)

        // 9. 验证通用非 RJ 正式编目兼容（DMM / 商业编号 / 带元数据通用档案代号）及纯文件/路径拦截
        XCTAssertTrue(Work.isFormalCatalogCode("RJ01555555"))
        XCTAssertTrue(Work.isFormalCatalogCode("d_123456"))
        XCTAssertEqual(Work.normalizedDMMDoujinCode("d_123456"), "D_123456")
        XCTAssertNotNil(Work.dmmDoujinURL(for: "D_123456"))
        XCTAssertNil(Work.dmmDoujinURL(for: "RJ01555555"))
        XCTAssertFalse(Work.isFormalCatalogCode("ABCD-1234", hasStructuredMetadata: false))
        XCTAssertTrue(Work.isFormalCatalogCode("ABCD-1234", hasStructuredMetadata: true))
        XCTAssertTrue(Work.isFormalCatalogCode("ARCHIVE-0042", hasStructuredMetadata: true))
        XCTAssertFalse(Work.isFormalCatalogCode("track01.mp3", hasStructuredMetadata: true))
        XCTAssertFalse(Work.isFormalCatalogCode("/folder/sub", hasStructuredMetadata: true))

        // 10. 验证自建播放列表外页混排与单一内容类型分页切片
        let olderPl = PlaylistSummary(
            id: "srv-1",
            name: "服务端旧歌单",
            updatedAt: "2025-12-20T10:00:00Z"
        )
        let newerLocalPl = LocalPersonalPlaylist(
            id: UUID(),
            scopeKey: "selfhosted_\(UUID().uuidString)",
            title: "本地新歌单",
            createdAt: baseTime,
            updatedAt: Date(timeIntervalSince1970: 1_766_800_000),
            entries: []
        )
        let mergedPlaylists = SelfHostedUnifiedPlaylistItem.merge(local: [newerLocalPl], catalog: [olderPl])
        XCTAssertEqual(mergedPlaylists.count, 2)
        if case .local(let firstPl) = mergedPlaylists[0] {
            XCTAssertEqual(firstPl.title, "本地新歌单")
        } else {
            XCTFail("期望更新的本地歌单排在首位")
        }

        // 11. 验证播放与完播仅更新继续收听断点，不再自动打上「在听 / 听过」进度标记
        let autoMarkWork = try makeWebWork(rawKey: "RJ01444444", title: "播完不自动打标作品")
        let autoKey = try XCTUnwrap(autoMarkWork.sourceMount?.identityKey)
        store.recordExternalWebPlayback(
            work: autoMarkWork,
            trackKey: "t1",
            trackTitle: "Track 1",
            position: 45,
            duration: 300,
            completed: false
        )
        XCTAssertNil(store.webWorkProgress(autoMarkWork))
        store.recordExternalWebPlayback(
            work: autoMarkWork,
            trackKey: "t1",
            trackTitle: "Track 1",
            position: 300,
            duration: 300,
            completed: true
        )
        XCTAssertNil(store.webWorkProgress(autoMarkWork))
        XCTAssertEqual(store.webWorkRecord(for: autoKey)?.lastPlayedAt, nil)

        // 12. 验证跨小时大跨度后台收听按真实时段分桶累计且不被 900s 阈值拆断
        var utcCal = Calendar(identifier: .gregorian)
        utcCal.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        let startAnchor = Date(timeIntervalSince1970: 1_766_576_400) // 2025-12-24 11:40:00 UTC
        let crossDayKey = ExternalPersonalLibraryStore.dayKey(for: startAnchor, calendar: utcCal)
        store.recordExternalListeningDelta(seconds: 0, track: track, isNewTrackPlay: true, at: startAnchor, calendar: utcCal)
        store.recordExternalListeningDelta(
            seconds: 1800,
            track: track,
            isNewTrackPlay: false,
            at: startAnchor.addingTimeInterval(1800),
            calendar: utcCal
        )
        let longSession = store.externalProjectedSessions(forDayKey: crossDayKey).last
        XCTAssertEqual(longSession?.durationSeconds ?? 0, 1800, accuracy: 0.1)
        XCTAssertEqual(longSession?.hourBuckets[11] ?? 0, 1200, accuracy: 0.1)
        XCTAssertEqual(longSession?.hourBuckets[12] ?? 0, 600, accuracy: 0.1)

        // 13. 验证签名前端签名流剥离与数组单条容错解码
        XCTAssertNil(LocalFileTreeTrackRecord.strippedSignedStreamURL("https://example.com/a.mp3?sign=abc123"))
        XCTAssertEqual(
            LocalFileTreeTrackRecord.strippedSignedStreamURL("https://example.com/a.mp3"),
            "https://example.com/a.mp3"
        )
        let lossyJSON = #"{"version":2,"webWorks":[{"bad":true}],"fileTreeTracks":[],"playlists":[],"dailyStats":[],"dailySessions":[]}"#
        let lossySnap = try JSONDecoder().decode(ExternalPersonalLibrarySnapshot.self, from: Data(lossyJSON.utf8))
        XCTAssertTrue(lossySnap.webWorks.isEmpty)

        // 14. 验证自建目录曲目播完记住「已听完」状态且不自动改动手动进度标记
        let shScope = ExternalLibraryScope.selfHosted(UUID())
        let shTrack = AudioTrack(
            id: "sh-dir-1",
            title: "Track01.mp3",
            streamUrl: "https://selfhosted.example.test/api/media/stream/12/0",
            album: "FolderA",
            duration: 180,
            workId: 12,
            hash: "12/0",
            mediaRoute: .selfHosted(headers: [:]),
            isFromDirectoryTree: true,
            selfHostedDirectoryKey: "12"
        )
        store.recordFileTreeTrackPlayback(
            scope: shScope,
            track: shTrack,
            directoryPath: "FolderA",
            rawWorkKey: "12",
            position: 180,
            duration: 180,
            completed: true
        )
        let shKey = store.trackIdentityKey(
            scope: shScope,
            providerID: "selfhosted",
            instanceID: shScope.scopeKey,
            rawWorkKey: "12",
            rawTrackKey: "12/0"
        )
        let storedShTrack = store.trackRecord(scope: shScope, identityKey: shKey)
        XCTAssertEqual(storedShTrack?.hasCompletedPlayback, true)
        XCTAssertNil(storedShTrack?.progress)

        // 15. 验证进度长按菜单文案映射与默认「继续收听」6 条上限一致
        XCTAssertEqual(ReviewProgress.marked.workMenuLocalizationKey, "想听作品")
        XCTAssertEqual(ReviewProgress.listening.workMenuLocalizationKey, "在听作品")
        XCTAssertEqual(ReviewProgress.listened.workMenuLocalizationKey, "听过作品")
        XCTAssertEqual(ReviewProgress.replay.workMenuLocalizationKey, "重听作品")
        XCTAssertEqual(ReviewProgress.postponed.workMenuLocalizationKey, "搁置作品")
        XCTAssertLessThanOrEqual(store.continueListeningWebWorks().count, 6)
        XCTAssertLessThanOrEqual(store.continueListeningFileTreeTracks(scope: .external).count, 6)

        // 16. 验证文件树音轨 2 分钟门槛、跨小时分钟展示、已听完优先级与有效续播断点
        let previousLanguageValue = UserDefaults.standard.object(forKey: LanguagePreference.storageKey)
        UserDefaults.standard.set("zh-Hans", forKey: LanguagePreference.storageKey)
        defer {
            if let previousLanguageValue {
                UserDefaults.standard.set(previousLanguageValue, forKey: LanguagePreference.storageKey)
            } else {
                UserDefaults.standard.removeObject(forKey: LanguagePreference.storageKey)
            }
        }
        XCTAssertNil(LocalFileTreeTrackRecord.formattedListenedStatusLabel(position: nil, completed: false))
        XCTAssertNil(LocalFileTreeTrackRecord.formattedListenedStatusLabel(position: 119.9, completed: false))
        XCTAssertEqual(LocalFileTreeTrackRecord.formattedListenedStatusLabel(position: 120, completed: false)?.text, "已听 2 分")
        XCTAssertEqual(LocalFileTreeTrackRecord.formattedListenedStatusLabel(position: 120, completed: false)?.isCompleted, false)
        XCTAssertEqual(LocalFileTreeTrackRecord.formattedListenedStatusLabel(position: 4800, completed: false)?.text, "已听 80 分")
        XCTAssertEqual(LocalFileTreeTrackRecord.formattedListenedStatusLabel(position: 30, completed: true)?.text, "已听完")
        XCTAssertEqual(LocalFileTreeTrackRecord.formattedListenedStatusLabel(position: 30, completed: true)?.isCompleted, true)

        XCTAssertNil(LocalFileTreeTrackRecord.validResumePosition(position: 4.9, duration: 100, completed: false))
        XCTAssertEqual(LocalFileTreeTrackRecord.validResumePosition(position: 5.0, duration: 100, completed: false), 5.0)
        XCTAssertNil(LocalFileTreeTrackRecord.validResumePosition(position: 95.0, duration: 100, completed: false))
        XCTAssertNil(LocalFileTreeTrackRecord.validResumePosition(position: 50.0, duration: 100, completed: true))
    }

    func testClearSelfHostedPlaybackProgressPreservesBookmarksAndReviews() throws {
        let (store, rootURL) = makeIsolatedStore()
        defer { try? FileManager.default.removeItem(at: rootURL) }

        let serverID = UUID()
        let scope = ExternalLibraryScope.selfHosted(serverID)
        let node = try TrackNode(
            type: .audio,
            title: "01.wav",
            hash: "42/0",
            workTitle: "音轨目录 A",
            mediaStreamUrl: "https://koe.example.com/api/media/stream/42/0",
            duration: 600
        )
        let track = AudioTrack(
            id: "sh-dir-42-0",
            title: "01.wav",
            streamUrl: "https://koe.example.com/api/media/stream/42/0",
            album: "音轨目录 A",
            duration: 600,
            workId: 42,
            hash: "42/0",
            mediaRoute: .selfHosted(headers: [:]),
            isFromDirectoryTree: true,
            selfHostedDirectoryKey: "42"
        )

        store.toggleFileTreeTrackFavourite(
            scope: scope,
            providerID: "selfhosted",
            instanceID: scope.scopeKey,
            twoLetterCode: "自建",
            directoryPath: "音轨目录 A",
            rawWorkKey: "42",
            node: node,
            selfHostedWorkID: 42
        )
        store.setFileTreeTrackProgress(
            scope: scope,
            providerID: "selfhosted",
            instanceID: scope.scopeKey,
            twoLetterCode: "自建",
            directoryPath: "音轨目录 A",
            rawWorkKey: "42",
            node: node,
            progress: .listening,
            selfHostedWorkID: 42
        )
        let completedTrack = AudioTrack(
            id: "sh-dir-42-1",
            title: "02.wav",
            streamUrl: "https://koe.example.com/api/media/stream/42/1",
            album: "音轨目录 A",
            duration: 600,
            workId: 42,
            hash: "42/1",
            mediaRoute: .selfHosted(headers: [:]),
            isFromDirectoryTree: true,
            selfHostedDirectoryKey: "42"
        )
        store.recordFileTreeTrackPlayback(
            scope: scope,
            track: track,
            directoryPath: "音轨目录 A",
            rawWorkKey: "42",
            position: 185,
            duration: 600,
            completed: false
        )
        store.recordFileTreeTrackPlayback(
            scope: scope,
            track: completedTrack,
            directoryPath: "音轨目录 A",
            rawWorkKey: "42",
            position: 600,
            duration: 600,
            completed: true
        )

        let identityKey = store.trackIdentityKey(
            scope: scope,
            providerID: "selfhosted",
            instanceID: scope.scopeKey,
            rawWorkKey: "42",
            rawTrackKey: "42/0"
        )
        let completedKey = store.trackIdentityKey(
            scope: scope,
            providerID: "selfhosted",
            instanceID: scope.scopeKey,
            rawWorkKey: "42",
            rawTrackKey: "42/1"
        )
        XCTAssertEqual(store.trackRecord(scope: scope, identityKey: identityKey)?.lastPosition, 185)
        XCTAssertEqual(store.trackRecord(scope: scope, identityKey: completedKey)?.hasCompletedPlayback, true)

        store.clearSelfHostedPlaybackProgress(scope: scope)

        let cleared = store.trackRecord(scope: scope, identityKey: identityKey)
        let clearedCompleted = store.trackRecord(scope: scope, identityKey: completedKey)
        XCTAssertNotNil(cleared)
        XCTAssertTrue(cleared?.isFavourite == true)
        XCTAssertEqual(cleared?.progress, .listening)
        XCTAssertNil(cleared?.lastPlayedAt)
        XCTAssertNil(cleared?.lastPosition)
        XCTAssertFalse(cleared?.hasCompletedPlayback ?? true)
        XCTAssertNil(clearedCompleted, "无收藏、手动进度或歌单引用的完播记录在清空后应被移出存储")
    }

    func testExternalQualifiedSessionGuaranteesAtLeastOneTrackPlayCount() {
        let (store, root) = makeIsolatedStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let mount = SourceMountIdentity(
            providerID: ExternalSourceID.alistProvider,
            instanceID: ExternalSourceID.alistRainyAsmrInstance,
            rawWorkKey: "RPLAY/2025-07/suzu",
            catalogRJ: nil,
            sourcePageURL: nil,
            coverURL: nil,
            displayTitle: "suzu",
            sourceBadge: "RA"
        )
        let track = AudioTrack(
            id: "ra-track-1",
            title: "250729.mp3",
            streamUrl: "https://rainyasmr.com/d/RPLAY/250729.mp3",
            workId: LocalExternalWebWorkRecord.virtualWorkID(for: mount.identityKey),
            sourceId: nil,
            hash: "RPLAY/2025-07/suzu/250729.mp3",
            sourceMount: mount,
            mediaRoute: .external(ExternalMediaRoute(
                headers: [:],
                userAgent: "Neiro",
                supportsByteRangeCache: false,
                supportsAudioEffects: false,
                requiresPerPlaybackResolution: true
            )),
            isFromDirectoryTree: true
        )
        let now = Date()
        // 先以仅续播 delta 写入 >= 120s（isNewTrackPlay: false），验证不会显示 0 音轨数
        store.recordExternalListeningDelta(seconds: 660, track: track, isNewTrackPlay: false, at: now)
        let stats = store.externalStatsSlice(daysBack: 1, referenceDate: now)
        XCTAssertEqual(stats.itemCount, 1)
        XCTAssertEqual(stats.trackPlays, 1)
        XCTAssertEqual(stats.seconds, 660, accuracy: 0.1)
    }

    func testFileTreeReListenClearsCompletedFlagAndRestoresValidResumePosition() throws {
        let (store, root) = makeIsolatedStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let serverID = UUID()
        let scope = ExternalLibraryScope.selfHosted(serverID)
        let track = AudioTrack(
            id: "sh-dir-77-0",
            title: "track01.mp3",
            streamUrl: "https://koe.example.com/api/media/stream/77/0",
            album: "Folder77",
            duration: 600,
            workId: 77,
            hash: "77/0",
            mediaRoute: .selfHosted(headers: [:]),
            isFromDirectoryTree: true,
            selfHostedDirectoryKey: "77",
            selfHostedServerID: serverID
        )
        store.recordFileTreeTrackPlayback(
            scope: scope,
            track: track,
            directoryPath: "Folder77",
            rawWorkKey: "77",
            position: 600,
            duration: 600,
            completed: true
        )
        let key = store.trackIdentityKey(
            scope: scope,
            providerID: "selfhosted",
            instanceID: scope.scopeKey,
            rawWorkKey: "77",
            rawTrackKey: "77/0"
        )
        XCTAssertEqual(store.trackRecord(scope: scope, identityKey: key)?.hasCompletedPlayback, true)

        // 重听到达有效续播阈值后，必须清除已听完状态并恢复正常续播位置
        store.recordFileTreeTrackPlayback(
            scope: scope,
            track: track,
            directoryPath: "Folder77",
            rawWorkKey: "77",
            position: 45,
            duration: 600,
            completed: false
        )
        let relistened = store.trackRecord(scope: scope, identityKey: key)
        XCTAssertEqual(relistened?.hasCompletedPlayback, false)
        XCTAssertEqual(relistened?.validResumePosition, 45)
    }

    func testCorruptExternalSnapshotIsBackedUpAndNotOverwrittenWithEmptyState() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("neiro-ext-corrupt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let snapshotURL = root.appendingPathComponent(ExternalPersonalLibraryStore.externalSnapshotFileName, isDirectory: false)
        let corruptPayload = Data("{corrupt-json".utf8)
        try corruptPayload.write(to: snapshotURL, options: .atomic)

        let store = ExternalPersonalLibraryStore(externalDirectoryURL: root, selfHostedBaseURL: root)
        let backupURL = root.appendingPathComponent("external_library_v1.corrupt.json", isDirectory: false)
        XCTAssertEqual(try Data(contentsOf: backupURL), corruptPayload)

        let mount = SourceMountIdentity(
            providerID: ExternalSourceID.hentaiAsmrProvider,
            instanceID: "default",
            rawWorkKey: "https://www.hentaiasmr.moe/corrupt-check/",
            catalogRJ: nil,
            sourcePageURL: nil,
            coverURL: nil,
            displayTitle: "Check",
            sourceBadge: "HA"
        )
        let work = try Work(
            id: LocalExternalWebWorkRecord.virtualWorkID(for: mount.identityKey),
            title: "Check",
            sourceId: nil,
            sourceUrl: nil,
            circleName: nil,
            sourceMount: mount
        )
        store.toggleWebWorkFavourite(work)
        XCTAssertEqual(try Data(contentsOf: snapshotURL), corruptPayload, "解码失败期间不得静默空写覆盖原文件")

        // 自建目录快照损坏时同理不得空写覆盖
        let shScope = ExternalLibraryScope.selfHosted(UUID())
        let shDir = try XCTUnwrap(AccountStorageScope.scopeDirectory(forAccountKey: shScope.scopeKey, base: root))
        try FileManager.default.createDirectory(at: shDir, withIntermediateDirectories: true)
        let shURL = shDir.appendingPathComponent(ExternalPersonalLibraryStore.selfHostedFileTreeFileName, isDirectory: false)
        try corruptPayload.write(to: shURL, options: .atomic)
        _ = store.createPlaylist(title: "Blocked", scope: shScope)
        let shBackupURL = shDir.appendingPathComponent("filetree_library_v1.corrupt.json", isDirectory: false)
        XCTAssertEqual(try Data(contentsOf: shBackupURL), corruptPayload)
        XCTAssertEqual(try Data(contentsOf: shURL), corruptPayload)
    }

    func testPartialLossyArrayCorruptionBacksUpAndPreservesValidRecords() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("neiro-ext-partial-corrupt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let snapshotURL = root.appendingPathComponent(ExternalPersonalLibraryStore.externalSnapshotFileName, isDirectory: false)
        let payload = Data(#"{"version":2,"webWorks":"not-an-array","playlists":[{"id":"11111111-1111-1111-1111-111111111111","scopeKey":"external","title":"Keep","entries":[],"createdAt":"2026-12-27T00:00:00Z","updatedAt":"2026-12-27T00:00:00Z"}]}"#.utf8)
        try payload.write(to: snapshotURL, options: .atomic)

        let store = ExternalPersonalLibraryStore(externalDirectoryURL: root, selfHostedBaseURL: root)
        let backupURL = root.appendingPathComponent("external_library_v1.corrupt.json", isDirectory: false)
        XCTAssertEqual(try Data(contentsOf: backupURL), payload)
        XCTAssertEqual(store.playlists(for: .external).map(\.title), ["Keep"])
    }
}
