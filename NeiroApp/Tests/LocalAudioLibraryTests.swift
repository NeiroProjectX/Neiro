import XCTest
@testable import Neiro

final class LocalAudioLibraryTests: XCTestCase {

    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("NeiroLocalAudioTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - RJ 番号识别

    func testExtractRJCodeHandlesRJAndVJAndBJAndURL() {
        XCTAssertEqual(LocalWorkMetadataResolver.extractRJCode(from: "rj01254820_wav.zip"), "RJ01254820")
        XCTAssertEqual(LocalWorkMetadataResolver.extractRJCode(from: "VJ123456 音频合集"), "VJ123456")
        XCTAssertEqual(LocalWorkMetadataResolver.extractRJCode(from: "https://www.dlsite.com/maniax/work/=/product_id/RJ998877.html"), "RJ998877")
        XCTAssertNil(LocalWorkMetadataResolver.extractRJCode(from: "纯本地助眠白噪音合集"))
        XCTAssertNil(LocalWorkMetadataResolver.extractRJCode(from: "RJ123"))
    }

    // MARK: - 跨版本容器路径重定位

    func testLocalAudioPathResolverRebasesAcrossContainerUUIDChanges() throws {
        let sandbox = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let worksDir = sandbox
            .appendingPathComponent(LocalAudioSource.libraryFolderName, isDirectory: true)
            .appendingPathComponent(LocalAudioSource.worksFolderName, isDirectory: true)
        let workID = UUID()
        let fileURL = worksDir
            .appendingPathComponent(workID.uuidString, isDirectory: true)
            .appendingPathComponent("Files", isDirectory: true)
            .appendingPathComponent("01_track.mp3", isDirectory: false)
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([0x49, 0x44, 0x33]).write(to: fileURL)

        let staleOldContainerPath = "/var/mobile/Containers/Data/Application/OLD-UUID-1111/Library/Application Support/\(LocalAudioSource.libraryFolderName)/\(LocalAudioSource.worksFolderName)/\(workID.uuidString)/Files/01_track.mp3"
        let resolved = LocalAudioPathResolver.resolveExistingPath(staleOldContainerPath, worksDirectory: worksDir)
        XCTAssertEqual(resolved, fileURL.path)
        XCTAssertNil(LocalAudioPathResolver.resolveExistingPath("/missing/path/track.mp3", worksDirectory: worksDir))
    }

    func testDefaultHomeFeedFollowsLocalAudioVisibilityPreference() throws {
        let suiteName = "com.neiro.tests.localfeed.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set(HomeFeed.local.rawValue, forKey: InteractionPreferencesKeys.defaultHomeFeed)
        defaults.set(false, forKey: LocalAudioSource.homeVisibilityStorageKey)
        XCTAssertEqual(InteractionPreferences.defaultHomeFeed(defaults: defaults), .latest)

        defaults.set(true, forKey: LocalAudioSource.homeVisibilityStorageKey)
        XCTAssertEqual(InteractionPreferences.defaultHomeFeed(defaults: defaults), .local)
    }

    // MARK: - 壳目录剥离、历史开关与本地作品库增改删合

    func testAudioTrackLocalImportedRespectsHistoryPersistenceFlag() throws {
        let node = try TrackNode(
            type: .audio,
            title: "Track01.wav",
            hash: "local/uuid/Files/Track01.wav",
            mediaStreamUrl: "file:///tmp/Track01.wav"
        )
        let unbound = try XCTUnwrap(AudioTrack.localImported(
            from: node,
            sourcePath: "/tmp/Track01.wav",
            workId: -424242,
            sourceId: nil,
            artworkUrl: nil,
            lyricUrl: nil,
            workTitle: "Unbound Work",
            circleName: nil,
            subtitleContext: nil,
            voiceActors: nil
        ))
        XCTAssertTrue(unbound.mediaRoute.isLocal)
        XCTAssertFalse(unbound.mediaRoute.persistsListeningHistory)
        XCTAssertTrue(unbound.mediaRoute.persistsResumeCheckpoint)

        let bound = try XCTUnwrap(AudioTrack.localImported(
            from: node,
            sourcePath: "/tmp/Track01.wav",
            workId: 1254820,
            sourceId: "RJ01254820",
            artworkUrl: nil,
            lyricUrl: nil,
            workTitle: "Bound Work",
            circleName: "Circle",
            subtitleContext: nil,
            voiceActors: ["CV"]
        ))
        XCTAssertTrue(bound.mediaRoute.isLocal)
        XCTAssertFalse(bound.mediaRoute.persistsListeningHistory)
        XCTAssertTrue(bound.mediaRoute.persistsResumeCheckpoint)
    }

    func testContinueListeningSourceCodeForNegativeLocalID() {
        XCTAssertEqual(
            ContinueListeningSection.formattedSourceCode(workID: -512345678, sourceID: ""),
            NeiroLocalization.string("本地作品")
        )
    }

    @MainActor
    func testStoreScanMergeRematchUnlinkAndDelete() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = LocalAudioLibraryStore(rootDirectoryURL: root)
        let stagedUUID = UUID()
        let stagedWorkDir = root.appendingPathComponent("Staged-\(stagedUUID.uuidString)", isDirectory: true)
        let nestedDir = stagedWorkDir
            .appendingPathComponent("Files", isDirectory: true)
            .appendingPathComponent("RJ01234567_wrapper", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        try Data([0x01, 0x02]).write(to: nestedDir.appendingPathComponent("01.wav"))
        try Data("[00:01.00]hello".utf8).write(to: nestedDir.appendingPathComponent("01.lrc"))
        try Data([0xFF]).write(to: nestedDir.appendingPathComponent("._junk.wav"))

        let meta = LocalDLsiteMetadata(
            rjCode: "RJ01234567",
            title: "Test DLsite Work",
            circleName: "Test Circle",
            voiceActors: ["VA A"],
            tagNames: ["Binaural"],
            ageRating: "adult",
            releaseDate: "2026-01-01",
            price: 1320,
            officialPrice: 1320,
            isOnSale: false,
            discountRate: nil,
            rating: 4.8,
            rateCount: 120,
            dlCount: 500,
            remoteCoverURLString: nil,
            downloadedCoverData: nil
        )

        let committed = try await store.commitPreparedImport(
            localUUID: stagedUUID,
            stagedWorkDirectoryURL: stagedWorkDir,
            fallbackTitle: "RJ01234567_wrapper",
            metadata: meta
        )
        XCTAssertLessThan(committed.effectiveWorkID, 0)
        XCTAssertEqual(committed.legacyRJNumericID, 1234567)
        XCTAssertEqual(committed.rjCode, "RJ01234567")
        XCTAssertEqual(committed.audioTrackCount, 1)
        XCTAssertEqual(committed.subtitleCount, 1)
        XCTAssertTrue(committed.toWork().isLocalImported)
        XCTAssertTrue(committed.toWork().hasRealRJ)

        // 同一 RJ 再次导入不同版本音轨时自动合并，不新增重复条目。
        let secondUUID = UUID()
        let secondStage = root.appendingPathComponent("Staged-\(secondUUID.uuidString)", isDirectory: true)
        let secondFiles = secondStage.appendingPathComponent("Files", isDirectory: true)
        try FileManager.default.createDirectory(at: secondFiles, withIntermediateDirectories: true)
        try Data([0x03, 0x04, 0x05]).write(to: secondFiles.appendingPathComponent("02_mp3.mp3"))
        let merged = try await store.commitPreparedImport(
            localUUID: secondUUID,
            stagedWorkDirectoryURL: secondStage,
            fallbackTitle: "MP3 Version",
            metadata: meta
        )
        XCTAssertEqual(store.works.count, 1)
        XCTAssertEqual(merged.localUUID, stagedUUID)
        XCTAssertEqual(merged.audioTrackCount, 2)

        // 同一 RJ 再次导入同路径且同大小的重复文件时自动去重，不导致体积翻倍或生成冗余目录。
        let bytesBeforeDuplicate = merged.totalBytes
        let dupUUID = UUID()
        let dupStage = root.appendingPathComponent("Staged-\(dupUUID.uuidString)", isDirectory: true)
        let dupFiles = dupStage.appendingPathComponent("Files", isDirectory: true)
        try FileManager.default.createDirectory(at: dupFiles, withIntermediateDirectories: true)
        try Data([0x03, 0x04, 0x05]).write(to: dupFiles.appendingPathComponent("02_mp3.mp3"))
        let deduplicated = try await store.commitPreparedImport(
            localUUID: dupUUID,
            stagedWorkDirectoryURL: dupStage,
            fallbackTitle: "RJ01234567",
            metadata: meta
        )
        XCTAssertEqual(store.works.count, 1)
        XCTAssertEqual(deduplicated.audioTrackCount, 2)
        XCTAssertEqual(deduplicated.totalBytes, bytesBeforeDuplicate)

        // 解除关联后仍保持负 ID，展示回退为「本地作品」占位，且无 RJ 重复指纹检测可命中同标题同体量作品。
        let rawUnlinked = try store.rematchWork(workID: deduplicated.effectiveWorkID, metadata: nil)
        let unlinkedRecord = try XCTUnwrap(rawUnlinked)
        XCTAssertLessThan(unlinkedRecord.effectiveWorkID, 0)
        XCTAssertFalse(unlinkedRecord.hasRJ)
        XCTAssertEqual(unlinkedRecord.toWork().displayId, NeiroLocalization.string("本地作品"))
        XCTAssertNotNil(
            store.existingDuplicateRecord(
                fallbackTitle: unlinkedRecord.localFallbackTitle,
                audioTrackCount: unlinkedRecord.audioTrackCount,
                totalBytes: unlinkedRecord.totalBytes
            )
        )

        await store.deleteWork(workID: unlinkedRecord.effectiveWorkID)
        XCTAssertTrue(store.works.isEmpty)
    }

    func testHTMLFallbackExtractsOutlineTagsVoiceActorsReleaseDateAndAge() {
        let html = """
        <html>
        <head>
        <script type="application/ld+json">
        {"@type":"Product","name":"テスト作品","brand":{"name":"テストサークル"},"offers":{"price":924},"hasAdultConsideration":"https://schema.org/SexualContentConsideration"}
        </script>
        </head>
        <body>
        <table id="work_outline">
        <tr><th>販売日</th><td><a href="#">2026年04月01日</a></td></tr>
        <tr><th>声優</th><td><a href="#">声優A</a> / <a href="#">声優B</a></td></tr>
        <tr><th>年齢指定</th><td><span>18禁</span></td></tr>
        <tr><th>ジャンル</th><td><div class="work_genre"><a href="#">バイノーラル</a><a href="#">耳かき</a></div></td></tr>
        </table>
        </body>
        </html>
        """
        let rich = ExternalDLsiteMetadataClient.parseRichProductFromHTML(html)
        XCTAssertEqual(rich?.normalizedTitle, "テスト作品")
        XCTAssertEqual(rich?.makerName, "テストサークル")
        XCTAssertEqual(rich?.price, 924)
        XCTAssertEqual(rich?.registDate, "2026-04-01")
        XCTAssertEqual(rich?.normalizedAgeRating, "adult")
        XCTAssertEqual(rich?.genreNames, ["バイノーラル", "耳かき"])
        XCTAssertEqual(rich?.creaters?.voiceBy?.compactMap(\.name), ["声優A", "声優B"])
    }

    func testPlaceholderDLsiteCoverURLsAreFilteredAndStaleCoverFallsBack() throws {
        XCTAssertNil(ExternalDLsiteArtwork.normalizedRemoteImageURL("https://www.dlsite.com/images/web/home/no_img_main.gif"))
        XCTAssertNil(ExternalDLsiteArtwork.normalizedRemoteImageURL("//www.dlsite.com/images/web/common/no_image.jpg"))
        XCTAssertNil(ExternalDLsiteArtwork.normalizedRemoteImageURL("https://img.dlsite.jp/modpub/images2/work/doujin/nowprinting.jpg"))
        XCTAssertNotNil(ExternalDLsiteArtwork.normalizedRemoteImageURL("https://img.dlsite.jp/modpub/images2/work/doujin/RJ01725000/RJ01724138_img_main.jpg"))

        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let uuid = UUID()
        let workDir = root.appendingPathComponent(uuid.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        try Data([0x47, 0x49, 0x46]).write(to: workDir.appendingPathComponent("dlsite_cover.jpg"))

        let record = LocalWorkRecord(
            localUUID: uuid,
            title: "Placeholder Test",
            localFallbackTitle: "Placeholder Test",
            rjCode: "RJ01724138",
            importedAt: Date(),
            totalBytes: 100,
            totalDurationSeconds: 60,
            audioTrackCount: 1,
            subtitleCount: 0,
            skippedUnsupportedAudioCount: 0,
            localCoverRelativePath: "dlsite_cover.jpg",
            remoteCoverURLString: "https://www.dlsite.com/images/web/home/no_img_main.gif",
            circleName: nil,
            voiceActors: [],
            tagNames: [],
            releaseDate: nil,
            price: nil,
            officialPrice: nil,
            isOnSale: nil,
            discountRate: nil,
            ageRating: nil,
            rating: nil,
            rateCount: nil,
            dlCount: nil,
            tree: []
        )
        XCTAssertNil(record.coverURL(worksRootURL: root))
    }

    func testSearchEntityDecodesNestedI18nAndHistoricalNames() throws {
        let json = """
        {
          "id": 493,
          "name": "ABO",
          "count": 3,
          "i18n": {
            "en-us": {"name": "Omegaverse", "history": []},
            "ja-jp": {"name": "オメガバース"},
            "zh-cn": {
              "name": "ABO世界观",
              "history": [
                {"name": "ABO", "deprecatedAt": 1754969048201},
                {"name": "双声道旧称", "deprecatedAt": 1795785224708}
              ]
            }
          }
        }
        """
        let entity = try JSONDecoder().decode(SearchEntity.self, from: Data(json.utf8))
        XCTAssertEqual(entity.id, "493")
        XCTAssertEqual(entity.i18n?["ja-jp"], "オメガバース")
        XCTAssertEqual(entity.i18n?["zh-cn"], "ABO世界观")
        XCTAssertEqual(entity.i18n?["en-us"], "Omegaverse")
        XCTAssertTrue(entity.allNames.contains("双声道旧称"))
        XCTAssertTrue(entity.matchesNormalized("オメガバース"))
        XCTAssertTrue(entity.matchesNormalized("双声道旧称"))
    }

    @MainActor
    func testCorruptManifestPreservesExistingWorkDirectories() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let libraryRoot = root.appendingPathComponent(LocalAudioSource.libraryFolderName, isDirectory: true)
        let worksRoot = libraryRoot.appendingPathComponent(LocalAudioSource.worksFolderName, isDirectory: true)
        let sampleWorkDir = worksRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: sampleWorkDir, withIntermediateDirectories: true)
        try Data([0x01, 0x02]).write(to: sampleWorkDir.appendingPathComponent("track.wav"))
        try? FileManager.default.setAttributes([.creationDate: Date(timeIntervalSinceNow: -120)], ofItemAtPath: sampleWorkDir.path)
        let manifestURL = libraryRoot.appendingPathComponent("manifest_v1.json")
        try Data("{corrupt json".utf8).write(to: manifestURL)

        let store = LocalAudioLibraryStore(rootDirectoryURL: root)
        XCTAssertTrue(store.works.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sampleWorkDir.path))
        XCTAssertEqual(try? Data(contentsOf: manifestURL), Data("{corrupt json".utf8))
    }

    func testHTMLFallbackExtractsNestedVoiceActorsPlainTextAndRightStats() {
        let html = """
        <html>
        <head><meta property="og:title" content="タイトル [社团] | DLsite" /></head>
        <body>
        <span class="maker_name"><a href="#">社团</a></span>
        <meta itemprop="ratingValue" content="4.44" />
        <meta itemprop="ratingCount" content="9" />
        <meta itemprop="price" content="1078" />
        <dl><dt>販売数</dt><dd>822</dd><dt>レビュー数</dt><dd>1</dd></dl>
        <table id="work_outline">
        <tr><th><span>声優</span></th><td>御子柴泉 / 声優B</td></tr>
        <tr><th>年齢指定</th><td><span>18禁</span></td></tr>
        <tr><th>ジャンル</th><td><div class="main_genre"><a href="#">純愛</a></div></td></tr>
        </table>
        </body>
        </html>
        """
        let rich = ExternalDLsiteMetadataClient.parseRichProductFromHTML(html)
        XCTAssertEqual(rich?.normalizedTitle, "タイトル")
        XCTAssertEqual(rich?.normalizedCircleName, "社团")
        XCTAssertEqual(rich?.voiceActorNames, ["御子柴泉", "声優B"])
        XCTAssertEqual(rich?.dlCount, 822)
        XCTAssertEqual(rich?.reviewCount, 1)
        XCTAssertEqual(rich?.rateCount, 9)
        XCTAssertEqual(rich?.rateAverage2dp, 4.44)
        XCTAssertEqual(rich?.genreNames, ["純愛"])
    }

    @MainActor
    func testLocalStoreBackfillsMissingDLsiteMetadataOncePerSession() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = LocalAudioLibraryStore(rootDirectoryURL: root)
        let stagedUUID = UUID()
        let stagedDir = root.appendingPathComponent("Staged-\(stagedUUID.uuidString)", isDirectory: true)
        let filesDir = stagedDir.appendingPathComponent("Files", isDirectory: true)
        try FileManager.default.createDirectory(at: filesDir, withIntermediateDirectories: true)
        try Data([0x01, 0x02]).write(to: filesDir.appendingPathComponent("01.wav"))

        let partialMeta = LocalDLsiteMetadata(
            rjCode: "RJ01234567",
            title: "Incomplete Work",
            circleName: "Circle A",
            voiceActors: [],
            tagNames: ["纯爱"],
            ageRating: "adult",
            releaseDate: nil,
            price: 1078,
            officialPrice: 1078,
            isOnSale: false,
            discountRate: nil,
            rating: nil,
            rateCount: nil,
            reviewCount: nil,
            dlCount: nil,
            remoteCoverURLString: nil,
            downloadedCoverData: nil
        )
        let committed = try await store.commitPreparedImport(
            localUUID: stagedUUID,
            stagedWorkDirectoryURL: stagedDir,
            fallbackTitle: "Incomplete Work",
            metadata: partialMeta
        )
        XCTAssertTrue(committed.needsDLsiteMetadataBackfill)

        final class FetchCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func increment() {
                lock.lock()
                value += 1
                lock.unlock()
            }
            var count: Int {
                lock.lock()
                defer { lock.unlock() }
                return value
            }
        }
        let fetchCounter = FetchCounter()
        await store.backfillMissingDLsiteMetadataIfNeeded(workID: committed.effectiveWorkID) { rj in
            fetchCounter.increment()
            return LocalDLsiteMetadata(
                rjCode: rj,
                title: "Incomplete Work",
                circleName: "Circle A",
                voiceActors: ["御子柴泉"],
                tagNames: ["纯爱"],
                ageRating: "adult",
                releaseDate: nil,
                price: 1078,
                officialPrice: 1078,
                isOnSale: false,
                discountRate: nil,
                rating: 4.44,
                rateCount: 9,
                reviewCount: 1,
                dlCount: 822,
                remoteCoverURLString: nil,
                downloadedCoverData: nil
            )
        }
        XCTAssertEqual(fetchCounter.count, 1)
        let updated = try XCTUnwrap(store.record(forWorkID: committed.effectiveWorkID))
        XCTAssertEqual(updated.voiceActors, ["御子柴泉"])
        XCTAssertEqual(updated.rating, 4.44)
        XCTAssertEqual(updated.rateCount, 9)
        XCTAssertEqual(updated.reviewCount, 1)
        XCTAssertEqual(updated.dlCount, 822)
        XCTAssertFalse(updated.needsDLsiteMetadataBackfill)

        await store.backfillMissingDLsiteMetadataIfNeeded(workID: committed.effectiveWorkID) { _ in
            fetchCounter.increment()
            return nil
        }
        XCTAssertEqual(fetchCounter.count, 1, "同会话同编号不应重复触发后台补全")

        let partialRematch = LocalDLsiteMetadata(
            rjCode: "RJ09876543",
            title: "Rematched Incomplete",
            circleName: "Circle B",
            voiceActors: [],
            tagNames: [],
            ageRating: "adult",
            releaseDate: nil,
            price: 880,
            officialPrice: 880,
            isOnSale: false,
            discountRate: nil,
            rating: nil,
            rateCount: nil,
            reviewCount: nil,
            dlCount: nil,
            remoteCoverURLString: nil,
            downloadedCoverData: nil
        )
        _ = try store.rematchWork(workID: committed.effectiveWorkID, metadata: partialRematch)
        await store.backfillMissingDLsiteMetadataIfNeeded(workID: committed.effectiveWorkID) { rj in
            fetchCounter.increment()
            return LocalDLsiteMetadata(
                rjCode: rj,
                title: "Rematched Complete",
                circleName: "Circle B",
                voiceActors: ["逢坂成美"],
                tagNames: ["舔耳"],
                ageRating: "adult",
                releaseDate: nil,
                price: 660,
                officialPrice: 880,
                isOnSale: true,
                discountRate: 25,
                rating: 4.9,
                rateCount: 24,
                reviewCount: 3,
                dlCount: 362,
                remoteCoverURLString: nil,
                downloadedCoverData: nil
            )
        }
        XCTAssertEqual(fetchCounter.count, 2, "重新匹配后应解除同会话锁定并允许补全缺失字段")
        let rematched = try XCTUnwrap(store.record(forWorkID: committed.effectiveWorkID))
        XCTAssertEqual(rematched.price, 660)
        XCTAssertEqual(rematched.reviewCount, 3)
        XCTAssertEqual(rematched.dlCount, 362)
        XCTAssertEqual(rematched.voiceActors, ["逢坂成美"])
    }

    @MainActor
    func testLocalWorkTracksMatchSubtitlesAcrossFoldersWhileIsolatingDuplicateDirectories() throws {
        let sandbox = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let worksDir = sandbox.appendingPathComponent("Works", isDirectory: true)
        let workID = UUID()
        let filesDir = worksDir
            .appendingPathComponent(workID.uuidString, isDirectory: true)
            .appendingPathComponent("Files", isDirectory: true)

        let relPaths = [
            "WAV/01.wav",
            "字幕/01.lrc",
            "台本/02.txt",
            "02.wav",
            "readme.txt",
            "Disc/03.wav",
            "Disc/03.lrc"
        ]
        for rel in relPaths {
            let fileURL = filesDir.appendingPathComponent(rel, isDirectory: false)
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("[00:01.00]Line".utf8).write(to: fileURL)
        }

        let tree: [LocalTrackNodeRecord] = [
            LocalTrackNodeRecord(kind: .folder, title: "WAV", relativePath: "WAV", byteCount: 0, duration: nil, formatHint: nil, children: [
                LocalTrackNodeRecord(kind: .audio, title: "01.wav", relativePath: "WAV/01.wav", byteCount: 16, duration: 10, formatHint: "wav", children: nil)
            ]),
            LocalTrackNodeRecord(kind: .folder, title: "字幕", relativePath: "字幕", byteCount: 0, duration: nil, formatHint: nil, children: [
                LocalTrackNodeRecord(kind: .subtitle, title: "01.lrc", relativePath: "字幕/01.lrc", byteCount: 16, duration: nil, formatHint: "lrc", children: nil)
            ]),
            LocalTrackNodeRecord(kind: .folder, title: "台本", relativePath: "台本", byteCount: 0, duration: nil, formatHint: nil, children: [
                LocalTrackNodeRecord(kind: .subtitle, title: "02.txt", relativePath: "台本/02.txt", byteCount: 16, duration: nil, formatHint: "txt", children: nil)
            ]),
            LocalTrackNodeRecord(kind: .audio, title: "02.wav", relativePath: "02.wav", byteCount: 16, duration: 12, formatHint: "wav", children: nil),
            LocalTrackNodeRecord(kind: .subtitle, title: "readme.txt", relativePath: "readme.txt", byteCount: 16, duration: nil, formatHint: "txt", children: nil),
            LocalTrackNodeRecord(kind: .folder, title: "Disc", relativePath: "Disc", byteCount: 0, duration: nil, formatHint: nil, children: [
                LocalTrackNodeRecord(kind: .audio, title: "03.wav", relativePath: "Disc/03.wav", byteCount: 16, duration: 8, formatHint: "wav", children: nil)
            ]),
            LocalTrackNodeRecord(kind: .folder, title: "Disc", relativePath: "Disc", byteCount: 0, duration: nil, formatHint: nil, children: [
                LocalTrackNodeRecord(kind: .subtitle, title: "03.lrc", relativePath: "Disc/03.lrc", byteCount: 16, duration: nil, formatHint: "lrc", children: nil)
            ])
        ]

        let record = LocalWorkRecord(
            localUUID: workID,
            title: "Cross-Folder Subtitles",
            localFallbackTitle: "Cross-Folder Subtitles",
            rjCode: nil,
            importedAt: Date(),
            totalBytes: 112,
            totalDurationSeconds: 30,
            audioTrackCount: 3,
            subtitleCount: 3,
            skippedUnsupportedAudioCount: 0,
            localCoverRelativePath: nil,
            remoteCoverURLString: nil,
            circleName: nil,
            voiceActors: [],
            tagNames: [],
            releaseDate: nil,
            price: nil,
            officialPrice: nil,
            isOnSale: nil,
            discountRate: nil,
            ageRating: nil,
            rating: nil,
            rateCount: nil,
            dlCount: nil,
            tree: tree
        )

        let vm = WorkDetailViewModel(work: record.toWork(), api: AsmrAPI())
        let nodes = record.toTrackNodes(worksRootURL: worksDir)
        let located = vm.buildLocalAudioTracks(from: nodes, record: record, worksRootURL: worksDir)
        let byTitle = Dictionary(uniqueKeysWithValues: located.map { ($0.track.title, $0.track) })

        XCTAssertTrue(byTitle["01.wav"]?.lyricUrl?.hasSuffix("/Files/%E5%AD%97%E5%B9%95/01.lrc") == true
                      || byTitle["01.wav"]?.lyricUrl?.hasSuffix("/Files/字幕/01.lrc") == true)
        XCTAssertTrue(byTitle["02.wav"]?.lyricUrl?.hasSuffix("/Files/%E5%8F%B0%E6%9C%AC/02.txt") == true
                      || byTitle["02.wav"]?.lyricUrl?.hasSuffix("/Files/台本/02.txt") == true)
        XCTAssertNil(byTitle["03.wav"]?.lyricUrl, "两个同名 Disc 目录下的独立字幕不能跨同名目录误匹配")
    }
}
