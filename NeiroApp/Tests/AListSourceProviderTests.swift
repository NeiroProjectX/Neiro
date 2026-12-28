import Foundation
import XCTest
@testable import Neiro

@MainActor
final class AListSourceProviderTests: XCTestCase {
    func testBrowseLoadsEveryServerPageBeforeApplyingVisiblePage() async throws {
        let entries = (0..<201).map { AListFixtureEntry("Folder \($0)", isDirectory: true) }
        let fixture = AListFixture(directories: ["library": entries])
        defer { fixture.close() }

        let page = try await fixture.provider.browse(inDirectory: "library", page: 4, pageSize: 60)

        XCTAssertEqual(page.totalCount, 201)
        XCTAssertEqual(page.items.count, 21)
        XCTAssertEqual(page.items.first?.sourceMount?.rawWorkKey, "library/Folder 180")
        XCTAssertEqual(page.items.last?.sourceMount?.rawWorkKey, "library/Folder 200")
        XCTAssertTrue(page.items.allSatisfy(\.isSourceDirectory))
        XCTAssertNil(page.currentDirectoryWork)
        XCTAssertEqual(fixture.server.requests.map(\.page), [1, 2])
        XCTAssertEqual(fixture.server.requests.map(\.pageSize), [200, 200])
        XCTAssertEqual(Set(fixture.server.requests.compactMap(\.path)), ["library"])

        _ = try await fixture.provider.browse(inDirectory: "library", page: 1, pageSize: 60)
        XCTAssertEqual(fixture.server.requests.count, 2, "翻可见页不重复读取服务器目录")
    }

    func testAudioAfterFirstTwoHundredEntriesRemainsPlayableBesideChildDirectories() async throws {
        let folders = (0..<200).map { AListFixtureEntry("Folder \($0)", isDirectory: true) }
        let fixture = AListFixture(directories: [
            "mixed": folders + [AListFixtureEntry("201.mp3")]
        ])
        defer { fixture.close() }

        let page = try await fixture.provider.browse(inDirectory: "mixed", page: 1, pageSize: 60)
        let work = try XCTUnwrap(page.currentDirectoryWork)
        XCTAssertEqual(work.sourceMount?.rawWorkKey, "mixed")
        XCTAssertFalse(work.isSourceDirectory)
        XCTAssertEqual(page.totalCount, 200, "音频入口不能变成虚假的子目录")
        XCTAssertEqual(page.items.count, 60)
        let ref = SourceWorkRef(descriptor: fixture.provider.descriptor, rawWorkKey: "mixed")
        let tracks = try await fixture.provider.fetchTracks(ref: ref)
        XCTAssertEqual(tracks.filter(\.isFolder).count, 200)
        XCTAssertEqual(tracks.first(where: \.isAudio)?.sourceTrackMount?.rawTrackKey, "mixed/201.mp3")
        XCTAssertEqual(fixture.server.requests.count, 2, "只翻当前目录，不探测二百个子目录")
    }

    func testLeafExposesCurrentWorkAndPreservesLiteralPathThroughMediaResolution() async throws {
        let directory = "合集/100%2F & #+ 空格"
        let filename = "01 %20 + 音频.mp3"
        let fixture = AListFixture(directories: [directory: [AListFixtureEntry(filename)]])
        defer { fixture.close() }

        let page = try await fixture.provider.browse(inDirectory: directory, page: 1, pageSize: 60)
        let work = try XCTUnwrap(page.currentDirectoryWork)
        XCTAssertTrue(page.items.isEmpty)
        XCTAssertEqual(page.totalCount, 0)
        XCTAssertFalse(work.isSourceDirectory)
        XCTAssertEqual(work.sourceMount?.rawWorkKey, directory)

        let ref = SourceWorkRef(descriptor: fixture.provider.descriptor, rawWorkKey: directory)
        let detailed = try await fixture.provider.fetchWork(ref: ref)
        let tracks = try await fixture.provider.fetchTracks(ref: ref)
        let rawTrackKey = try XCTUnwrap(tracks.first?.sourceTrackMount?.rawTrackKey)
        XCTAssertEqual(detailed.sourceMount?.identityKey, work.sourceMount?.identityKey)
        XCTAssertEqual(rawTrackKey, "\(directory)/\(filename)")
        let media = try await fixture.provider.resolveMedia(
            track: SourceTrackRef(work: ref, rawTrackKey: rawTrackKey))
        XCTAssertEqual(media.url.absoluteString, AListFixtureServer.mediaURL)
        XCTAssertEqual(fixture.server.requests.compactMap(\.path), [directory, rawTrackKey])
        XCTAssertEqual(fixture.server.requests.map(\.endpoint), ["/api/fs/list", "/api/fs/get"])
    }

    func testContainerWithoutDirectAudioLoadsItsRealChildren() async throws {
        let fixture = AListFixture(directories: [
            "parent": [AListFixtureEntry("child", isDirectory: true)]
        ])
        defer { fixture.close() }
        let ref = SourceWorkRef(descriptor: fixture.provider.descriptor, rawWorkKey: "parent")

        let work = try await fixture.provider.fetchWork(ref: ref)
        let children = try await fixture.provider.fetchChildWorks(ref: ref)
        let page = try await fixture.provider.browse(inDirectory: "parent", page: 1, pageSize: 60)

        XCTAssertEqual(work.sourceMount?.rawWorkKey, "parent")
        XCTAssertEqual(children.first?.sourceMount?.rawWorkKey, "parent/child")
        XCTAssertTrue(try XCTUnwrap(children.first).isSourceDirectory)
        XCTAssertNil(page.currentDirectoryWork)
        XCTAssertEqual(fixture.server.requests.count, 1)
    }

    func testSearchDirectoryRetainsNavigationIntentAndLiteralParentPath() async throws {
        let fixture = AListFixture(directories: [:], searchEntries: [
            AListFixtureEntry("子目录", isDirectory: true, parent: "/合集/100%2F/")
        ])
        defer { fixture.close() }

        let page = try await fixture.provider.search(keyword: "子目录", page: 1, pageSize: 20)
        let directory = try XCTUnwrap(page.items.first)
        XCTAssertTrue(directory.isSourceDirectory)
        XCTAssertEqual(directory.sourceMount?.rawWorkKey, "合集/100%2F/子目录")
        XCTAssertEqual(fixture.server.requests.map(\.endpoint), ["/api/fs/search"])
    }

    func testSearchFileHitsAreNotReportedAsDistinctWorkCount() async throws {
        let fixture = AListFixture(directories: [:], searchEntries: [
            AListFixtureEntry("01.mp3", parent: "/work/", type: 3),
            AListFixtureEntry("02.mp3", parent: "/work/", type: 3)
        ])
        defer { fixture.close() }
        let page = try await fixture.provider.search(keyword: "mp3", page: 1, pageSize: 20)
        XCTAssertEqual(page.items.count, 1)
        XCTAssertNil(page.totalCount, "命中文件数不能冒充合并后的作品数")
        XCTAssertEqual(page.totalPages, 1)
        XCTAssertTrue(page.pagination.allowsPageSizeSelection)
    }

    func testLaterPageFailureDoesNotCachePartialDirectory() async throws {
        let entries = (0..<201).map { AListFixtureEntry("Folder \($0)", isDirectory: true) }
        let fixture = AListFixture(directories: ["library": entries], failOnceOnPage: 2)
        defer { fixture.close() }

        do {
            _ = try await fixture.provider.browse(inDirectory: "library", page: 1, pageSize: 60)
            XCTFail("后续页失败必须暴露错误")
        } catch {
            XCTAssertEqual(error as? ExternalSourceError,
                           .remoteApplicationError(code: 500, message: "fixture failure"))
        }
        let reloaded = try await fixture.provider.browse(inDirectory: "library", page: 4, pageSize: 60)
        XCTAssertEqual(reloaded.totalCount, 201)
        XCTAssertEqual(reloaded.items.count, 21)
        XCTAssertEqual(fixture.server.requests.map(\.page), [1, 2, 1, 2])
    }

    func testRepeatedServerPageCannotProduceDuplicateDirectoryIdentities() async throws {
        let entries = (0..<201).map { AListFixtureEntry("Folder \($0)", isDirectory: true) }
        let fixture = AListFixture(directories: ["library": entries], repeatsFirstPage: true)
        defer { fixture.close() }
        do {
            _ = try await fixture.provider.browse(inDirectory: "library", page: 1, pageSize: 60)
            XCTFail("服务器忽略分页时不能缓存重复目录")
        } catch {
            XCTAssertEqual(error as? ExternalSourceError, .invalidResponse)
        }
        XCTAssertEqual(fixture.server.requests.map(\.page), [1, 2])
    }

    func testViewModelOpensContentDirectlyAndExplicitRefreshReloadsProvider() async throws {
        let fixture = AListFixture(directories: [
            "": [AListFixtureEntry("parent", isDirectory: true)],
            "parent": [AListFixtureEntry("old.mp3"), AListFixtureEntry("child", isDirectory: true)],
            "parent/child": [AListFixtureEntry("child.mp3")]
        ])
        defer { fixture.close() }
        let suiteName = "AListSourceProviderTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = ExternalSourcesSettings(defaults: defaults)
        settings.setEnabled(true)
        settings.setSelectedProviderID(fixture.provider.descriptor.identityKey)
        let registry = ExternalSourceRegistry(settings: settings)
        registry.register(fixture.provider)
        let vm = ExternalSourcesViewModel(registry: registry, settings: settings)

        await vm.loadInitialContent()
        let parentListing = vm.works
        let firstDetail = await vm.enterDirectory("parent")
        let initial = try XCTUnwrap(firstDetail)
        XCTAssertNotEqual(initial.id, 0)
        XCTAssertEqual(initial.sourceMount?.rawWorkKey, "parent")
        XCTAssertTrue(vm.directoryPath.isEmpty)
        XCTAssertNil(vm.currentDirectoryWork)
        XCTAssertEqual(vm.works, parentListing, "含文件的目录直接进入详情，保留原列表")
        let repeatedDetail = await vm.enterDirectory("parent")
        XCTAssertEqual(repeatedDetail?.id, initial.id)
        XCTAssertEqual(fixture.server.requests.count, 2, "重复进入详情复用已读取的目录")

        fixture.server.replaceDirectory("parent", entries: [
            AListFixtureEntry("new.mp3"), AListFixtureEntry("new child", isDirectory: true)
        ])
        await vm.refresh()
        XCTAssertNil(vm.error)
        let refreshedDetail = await vm.enterDirectory("parent")
        XCTAssertEqual(refreshedDetail?.id, initial.id, "刷新不改变目录身份")
        XCTAssertEqual(vm.works, parentListing, "刷新后进入详情仍保留原列表")
        let ref = SourceWorkRef(descriptor: fixture.provider.descriptor, rawWorkKey: "parent")
        let tracks = try await fixture.provider.fetchTracks(ref: ref)
        XCTAssertEqual(tracks.first(where: \.isAudio)?.title, "new.mp3")
        XCTAssertEqual(tracks.first(where: \.isFolder)?.title, "new child")
        XCTAssertEqual(fixture.server.requests.count, 4)
    }

    func testInlineDirectoryBrowseLoadsTracksInPlaceAndBuildsQueueWithCover() async throws {
        let fixture = AListFixture(directories: [
            "": [AListFixtureEntry("中文音声", isDirectory: true)],
            "中文音声": [AListFixtureEntry("7 鳐鱼", isDirectory: true)],
            "中文音声/7 鳐鱼": [
                AListFixtureEntry("track01.mp3"),
                AListFixtureEntry("notes.woff2")
            ]
        ])
        defer { fixture.close() }
        let suiteName = "AListSourceProviderTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = ExternalSourcesSettings(defaults: defaults)
        settings.setEnabled(true)
        settings.setSelectedProviderID(fixture.provider.descriptor.identityKey)
        let registry = ExternalSourceRegistry(settings: settings)
        registry.register(fixture.provider)
        let vm = ExternalSourcesViewModel(registry: registry, settings: settings)

        await vm.loadInitialContent()
        XCTAssertTrue(vm.showsDirectoryBreadcrumb)
        XCTAssertEqual(vm.directoryRootLabel, "ASMRMOON.COM")
        XCTAssertEqual(vm.works.map(\.title), ["中文音声"])

        await vm.openDirectoryInline("中文音声/7 鳐鱼")
        // 内联目录加载由异步子任务触发，等待队列解析任务落盘。
        for _ in 0..<120 where vm.isLoadingDirectoryNodes || vm.inlineDirectoryFiles.isEmpty {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertFalse(vm.isLoadingDirectoryNodes)
        XCTAssertEqual(vm.directoryPath, ["中文音声", "中文音声/7 鳐鱼"])
        let audioNode = try XCTUnwrap(vm.inlineDirectoryFiles.first(where: \.isAudio))
        let otherNode = try XCTUnwrap(vm.inlineDirectoryFiles.first(where: { !$0.isAudio }))
        XCTAssertEqual(audioNode.title, "track01.mp3")
        XCTAssertEqual(otherNode.title, "notes.woff2")
        let queue = try XCTUnwrap(vm.inlinePlaybackQueue(for: audioNode))
        XCTAssertEqual(queue.startIndex, 0)
        XCTAssertEqual(queue.tracks.count, 1)
        XCTAssertEqual(queue.tracks[0].artworkUrl, "https://asmrmoon.com/img/cover.jpeg")
    }

    func testConcurrentDetailReadsShareOneDirectoryRequest() async throws {
        let fixture = AListFixture(directories: [
            "mixed": [AListFixtureEntry("01.mp3"), AListFixtureEntry("child", isDirectory: true)]
        ])
        defer { fixture.close() }
        let ref = SourceWorkRef(descriptor: fixture.provider.descriptor, rawWorkKey: "mixed")
        async let work = fixture.provider.fetchWork(ref: ref)
        async let tracks = fixture.provider.fetchTracks(ref: ref)
        async let children = fixture.provider.fetchChildWorks(ref: ref)
        _ = try await (work, tracks, children)
        XCTAssertEqual(fixture.server.requests.count, 1)
    }

    func testAsmrGayUsesWWWEndpointWithExistingInstanceIdentity() async throws {
        let fixture = AListFixture(
            directories: ["/": [AListFixtureEntry("collection", isDirectory: true)]],
            profile: .asmrGay)
        defer { fixture.close() }
        let result = try await fixture.provider.browse(page: 1, pageSize: 60)
        XCTAssertEqual(fixture.server.requests.first?.host, "www.asmrgay.com")
        XCTAssertEqual(fixture.server.requests.first?.path, "/")
        XCTAssertEqual(result.items.first?.sourceMount?.instanceID, "asmrgay.com")
        XCTAssertEqual(result.items.first?.sourceMount?.rawWorkKey, "collection")
    }

    func testMoonFallbackCoverDoesNotReplaceCatalogCoverOrDirectorySemantics() async throws {
        let fixture = AListFixture(directories: [
            "": [AListFixtureEntry("普通目录", isDirectory: true),
                 AListFixtureEntry("RJ123456", isDirectory: true),
                 AListFixtureEntry("RJ01910002", isDirectory: true)],
            "普通目录": [AListFixtureEntry("01.mp3")]
        ])
        defer { fixture.close() }
        let root = try await fixture.provider.browse(page: 1, pageSize: 60)
        let directory = try XCTUnwrap(root.items.first { $0.title == "普通目录" })
        let catalog = try XCTUnwrap(root.items.first { $0.sourceMount?.catalogRJ != nil })
        XCTAssertTrue(directory.isSourceDirectory)
        XCTAssertEqual(directory.sourceMount?.coverURL?.absoluteString,
                       "https://asmrmoon.com/img/cover.jpeg")
        XCTAssertEqual(catalog.sourceMount?.coverURL?.host, "img.dlsite.jp")
        let legacyCatalog = try XCTUnwrap(root.items.first { $0.sourceMount?.catalogRJ == "RJ123456" })
        XCTAssertEqual(legacyCatalog.sourceMount?.coverURL?.path,
                       "/modpub/images2/work/doujin/RJ124000/RJ123456_img_main.jpg")
        let leaf = try await fixture.provider.browse(inDirectory: "普通目录", page: 1, pageSize: 60)
        XCTAssertEqual(leaf.currentDirectoryWork?.sourceMount?.coverURL, directory.sourceMount?.coverURL)
        XCTAssertEqual(leaf.currentDirectoryWork?.sourceMount?.identityKey, directory.sourceMount?.identityKey)
    }

    func testAllAttachmentsKeepTheirTypesAndPathsWithoutEnteringAudioQueue() async throws {
        let directory = "作品/100%2F & #+"
        let fixture = AListFixture(directories: [directory: [
            AListFixtureEntry("使用说明", isDirectory: true),
            AListFixtureEntry("01.mp3", type: 3),
            AListFixtureEntry("02.m3u8", type: 0),
            AListFixtureEntry("03.mp4", type: 2),
            AListFixtureEntry("cover.png", type: 5),
            AListFixtureEntry("readme.md", type: 4),
            AListFixtureEntry("字幕.srt", type: 4),
            AListFixtureEntry("特典.zip", type: 0)
        ]])
        defer { fixture.close() }
        let page = try await fixture.provider.browse(inDirectory: directory, page: 1, pageSize: 60)
        let work = try XCTUnwrap(page.currentDirectoryWork)
        let ref = SourceWorkRef(descriptor: fixture.provider.descriptor, rawWorkKey: directory)
        let nodes = try await fixture.provider.fetchTracks(ref: ref)
        let expected: [String: TrackNode.NodeType] = [
            "使用说明": .folder, "01.mp3": .audio, "02.m3u8": .video, "03.mp4": .video,
            "cover.png": .image, "readme.md": .text, "字幕.srt": .text, "特典.zip": .other
        ]
        XCTAssertEqual(nodes.count, expected.count)
        for node in nodes {
            XCTAssertEqual(node.type, expected[node.title])
            let path = "\(directory)/\(node.title)"
            XCTAssertEqual(node.sourceTrackMount?.rawTrackKey, path)
            XCTAssertEqual(node.hash, node.isFolder ? "dir:\(path)" : path)
            XCTAssertNil(node.mediaStreamUrl)
            XCTAssertNil(node.duration)
        }

        let suiteName = "AListAttachments.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = ExternalSourcesSettings(defaults: defaults)
        settings.setEnabled(true)
        let registry = ExternalSourceRegistry(settings: settings)
        registry.register(fixture.provider)
        let vm = WorkDetailViewModel(work: work, api: AsmrAPI(), externalSources: registry)
        await vm.load()
        XCTAssertNil(vm.error)
        XCTAssertEqual(vm.tracks.count, nodes.count)
        XCTAssertEqual(vm.audioTracks.map(\.hash), ["\(directory)/01.mp3"])
        XCTAssertNotNil(vm.audioTracks.first?.pendingSourceTrackRef)
        XCTAssertEqual(fixture.server.requests.map(\.endpoint), ["/api/fs/list"],
                       "详情首屏只读取目录，附件和音轨均不预解析媒体")
        await vm.cancelAndAwaitBackgroundTasks()
    }

    func testAttachmentOnlyAndEmptyDirectoriesKeepDistinctSuccessfulStates() async throws {
        let fixture = AListFixture(directories: [
            "attachments": [AListFixtureEntry("cover.jpg", type: 5),
                            AListFixtureEntry("readme.txt", type: 4), AListFixtureEntry("bonus.zip")],
            "empty": []
        ])
        defer { fixture.close() }
        let attachments = try await fixture.provider.browse(inDirectory: "attachments", page: 1, pageSize: 60)
        XCTAssertNotNil(attachments.currentDirectoryWork, "只有附件也能进入详情")
        XCTAssertTrue(attachments.items.isEmpty)
        let empty = try await fixture.provider.browse(inDirectory: "empty", page: 1, pageSize: 60)
        XCTAssertNil(empty.currentDirectoryWork)
        XCTAssertTrue(empty.items.isEmpty)
        XCTAssertEqual(empty.totalCount, 0)
        let ref = SourceWorkRef(descriptor: fixture.provider.descriptor, rawWorkKey: "empty")
        let work = try await fixture.provider.fetchWork(ref: ref)
        let tracks = try await fixture.provider.fetchTracks(ref: ref)
        XCTAssertEqual(work.sourceMount?.rawWorkKey, "empty")
        XCTAssertTrue(tracks.isEmpty, "真实空目录成功返回，不制造媒体错误")
        XCTAssertEqual(fixture.server.requests.count, 2)
    }

    func testFailedEmptyDirectoryReadCanBeRetried() async throws {
        let fixture = AListFixture(directories: ["empty": []], failOnceOnPage: 1)
        defer { fixture.close() }
        let ref = SourceWorkRef(descriptor: fixture.provider.descriptor, rawWorkKey: "empty")
        await assertFailure(.remoteApplicationError(code: 500, message: "fixture failure")) {
            _ = try await fixture.provider.fetchTracks(ref: ref)
        }
        let tracks = try await fixture.provider.fetchTracks(ref: ref)
        XCTAssertTrue(tracks.isEmpty)
        XCTAssertEqual(fixture.server.requests.count, 2, "请求失败不能缓存为成功空目录")
    }

    func testMediaResolutionKeepsHLSVideoAudioAndAttachmentKinds() async throws {
        let signedHLS = "https://media.example.test/list.M3U8?sign=value%3A4102444800"
        let cases: [(String, AListFixtureMedia, ExternalMediaKind)] = [
            ("01.mp3", AListFixtureMedia(type: 3), .progressiveAudio),
            ("02.mp4", AListFixtureMedia(type: 2), .progressiveVideo),
            ("03.m3u8", AListFixtureMedia("https://media.example.test/resource"), .hls),
            ("04", AListFixtureMedia(signedHLS, type: 2), .hls),
            ("voice", AListFixtureMedia("https://media.example.test/resource", type: 3), .progressiveAudio),
            ("video", AListFixtureMedia("https://media.example.test/resource", type: 2), .progressiveVideo),
            ("alias", AListFixtureMedia(), .progressiveAudio),
            ("cover.png", AListFixtureMedia(type: 5), .file),
            ("readme.md", AListFixtureMedia(type: 4), .file),
            ("bonus.zip", AListFixtureMedia(type: 0), .file),
            ("text", AListFixtureMedia(type: 4), .file)
        ]
        let fixture = AListFixture(directories: [:], media: Dictionary(uniqueKeysWithValues:
            cases.map { ("work/\($0.0)", $0.1) }))
        defer { fixture.close() }
        let ref = SourceWorkRef(descriptor: fixture.provider.descriptor, rawWorkKey: "work")
        for (name, response, expected) in cases {
            let media = try await fixture.provider.resolveMedia(
                track: SourceTrackRef(work: ref, rawTrackKey: "work/\(name)"))
            XCTAssertEqual(media.kind, expected, name)
            XCTAssertEqual(media.url.absoluteString, response.url)
            XCTAssertTrue(media.headers.isEmpty)
            XCTAssertFalse(media.supportsByteRangeCache)
            XCTAssertEqual(media.supportsAudioEffects, expected == .progressiveAudio)
            if name == "04" { XCTAssertEqual(media.expiresAt, Date(timeIntervalSince1970: 4_102_444_800)) }
        }
        XCTAssertEqual(fixture.server.requests.compactMap(\.path), cases.map { "work/\($0.0)" })
        XCTAssertTrue(fixture.server.requests.allSatisfy { request in
            request.endpoint == "/api/fs/get" && request.host == "asmrmoon.com"
                && request.method == "POST" && request.password == ""
                && request.authorization == nil && request.cookie == nil && request.referer == nil
                && request.userAgent == ExternalSourceRequestFactory.userAgent
        })
    }

    func testDirectoryListingUsesRequestedParentAndSearchCanFindRootAttachments() async throws {
        let fixture = AListFixture(directories: [
            "work": [AListFixtureEntry("01.mp3", parent: "/unrelated", type: 3)]
        ], searchEntries: [AListFixtureEntry("readme.md", parent: "/", type: 4)])
        defer { fixture.close() }
        let ref = SourceWorkRef(descriptor: fixture.provider.descriptor, rawWorkKey: "work")
        let tracks = try await fixture.provider.fetchTracks(ref: ref)
        XCTAssertEqual(tracks.first?.sourceTrackMount?.rawTrackKey, "work/01.mp3")
        let search = try await fixture.provider.search(keyword: "readme", page: 1, pageSize: 20)
        XCTAssertEqual(search.items.first?.sourceMount?.rawWorkKey, "/")
        XCTAssertFalse(try XCTUnwrap(search.items.first).isSourceDirectory)
    }

    func testSearchNonRootFileHitCollapsesIntoDirectoryRowWithoutFileTimestamp() async throws {
        let fixture = AListFixture(
            directories: [:],
            profile: .rainyAsmr,
            searchEntries: [
                AListFixtureEntry("250729.mp3", parent: "/RPLAY/2025-07/스즈_suzu", type: 3,
                                  modified: "2026-10-01T12:00:00Z")
            ]
        )
        defer { fixture.close() }
        let search = try await fixture.provider.search(keyword: "250729", page: 1, pageSize: 20)
        let first = try XCTUnwrap(search.items.first)
        XCTAssertEqual(first.sourceMount?.rawWorkKey, "RPLAY/2025-07/스즈_suzu")
        XCTAssertTrue(first.isSourceDirectory, "非根目录文件命中应折叠为目录条目展示")
        XCTAssertNil(first.externalMetadata?.sourceModifiedAt, "文件时间戳不得冒充目录修改时间")
    }

    func testReferencesCannotCrossInstancesOrDirectoryBoundaries() async throws {
        let fixture = AListFixture(directories: [:])
        defer { fixture.close() }
        let other = AListSourceProvider(profile: .asmrGay).descriptor
        let foreign = SourceWorkRef(descriptor: other, rawWorkKey: "work")
        await assertFailure(.providerUnavailable) {
            _ = try await fixture.provider.fetchWork(ref: foreign)
        }
        await assertFailure(.providerUnavailable) {
            _ = try await fixture.provider.resolveMedia(track: SourceTrackRef(work: foreign, rawTrackKey: "work/a.mp3"))
        }
        let ref = SourceWorkRef(descriptor: fixture.provider.descriptor, rawWorkKey: "work")
        for path in ["work-other/01.mp3", "work/../01.mp3", "work//01.mp3", "work"] {
            await assertFailure(.invalidResponse) {
                _ = try await fixture.provider.resolveMedia(track: SourceTrackRef(work: ref, rawTrackKey: path))
            }
        }
        await assertFailure(.invalidResponse) {
            _ = try await fixture.provider.fetchTracks(inDirectory: "work-other", ref: ref)
        }
        XCTAssertTrue(fixture.server.requests.isEmpty)
    }

    func testRootFilesRetainInstanceSpecificRequestPaths() async throws {
        for profile in AListInstanceProfile.all {
            let root = profile.requiresLeadingSlash ? "/" : ""
            let fixture = AListFixture(directories: [root: [AListFixtureEntry("01.mp3", type: 3)]], profile: profile)
            defer { fixture.close() }
            let page = try await fixture.provider.browse(page: 1, pageSize: 60)
            let work = try XCTUnwrap(page.currentDirectoryWork)
            XCTAssertEqual(work.sourceMount?.rawWorkKey, "/")
            let ref = SourceWorkRef(descriptor: fixture.provider.descriptor, rawWorkKey: "/")
            let nodes = try await fixture.provider.fetchTracks(ref: ref)
            let trackKey = try XCTUnwrap(nodes.first?.sourceTrackMount?.rawTrackKey)
            _ = try await fixture.provider.resolveMedia(track: SourceTrackRef(work: ref, rawTrackKey: trackKey))
            XCTAssertEqual(trackKey, "01.mp3")
            XCTAssertEqual(fixture.server.requests.compactMap(\.path), [root, "\(root)01.mp3"])
            XCTAssertEqual(Set(fixture.server.requests.compactMap(\.host)), [profile.baseURL.host!])
        }
    }

    func testNonHTTPSOrCredentialBearingMediaURLsAreRejected() async throws {
        for rawURL in ["http://media.example.test/01.mp3", "https:01.mp3",
                       "https://user:password@media.example.test/01.mp3"] {
            let fixture = AListFixture(directories: [:], media: ["work/01.mp3": AListFixtureMedia(rawURL)])
            defer { fixture.close() }
            let ref = SourceWorkRef(descriptor: fixture.provider.descriptor, rawWorkKey: "work")
            await assertFailure(.unsupportedMedia) {
                _ = try await fixture.provider.resolveMedia(track: SourceTrackRef(work: ref, rawTrackKey: "work/01.mp3"))
            }
        }
    }

    func testAsmrGayCatalogWorkWithoutCoverUsesNilFallback() async throws {
        let fixture = AListFixture(directories: ["/": [AListFixtureEntry("RJ123456", isDirectory: true)]],
                                   profile: .asmrGay)
        defer { fixture.close() }
        let page = try await fixture.provider.browse(page: 1, pageSize: 60)
        XCTAssertNil(page.items.first?.sourceMount?.coverURL)
        XCTAssertNil(AListInstanceProfile.asmrGay.fallbackCoverURL)
        XCTAssertNil(AListInstanceProfile.asmrGay.coverBaseURL)
    }

    func testVisiblePageOverflowReturnsEmptyPageWithCurrentWork() async throws {
        let fixture = AListFixture(directories: ["work": [
            AListFixtureEntry("child", isDirectory: true), AListFixtureEntry("01.mp3", type: 3)
        ]])
        defer { fixture.close() }
        let page = try await fixture.provider.browse(inDirectory: "work", page: Int.max, pageSize: 60)
        XCTAssertTrue(page.items.isEmpty)
        XCTAssertEqual(page.totalCount, 1)
        XCTAssertEqual(page.currentDirectoryWork?.sourceMount?.rawWorkKey, "work")
    }

    func testRizunyaEmojiJoinerPreservesDirectoryAndMediaPaths() async throws {
        // 线上响应的最小复现：U+200D 是 emoji 连接符，不是目录分隔符或控制指令。
        let directory = "日韩音声/Rizunya"
        let filename = "🌈🕒石❤️\u{200D}🩹の◯み自撮り動画💓.m3u8"
        let response = #"{"code":200,"message":"success","data":{"content":[{"name":"🌈🕒石❤️\u200d🩹の◯み自撮り動画💓.m3u8","size":16466,"is_dir":false,"type":2}],"total":1}}"#
        let fixture = AListFixture(directories: [:], rawResponses: [
            directory: AListFixtureResponse(data: Data(response.utf8))
        ])
        defer { fixture.close() }
        let page = try await fixture.provider.browse(inDirectory: directory, page: 1, pageSize: 60)
        XCTAssertEqual(page.currentDirectoryWork?.sourceMount?.rawWorkKey, directory)
        let ref = SourceWorkRef(descriptor: fixture.provider.descriptor, rawWorkKey: directory)
        let tracks = try await fixture.provider.fetchTracks(ref: ref)
        let node = try XCTUnwrap(tracks.first)
        let path = "\(directory)/\(filename)"
        XCTAssertEqual(tracks.count, 1)
        XCTAssertEqual(node.title, filename)
        XCTAssertEqual(node.type, .video)
        XCTAssertEqual(node.hash, path)
        XCTAssertEqual(node.sourceTrackMount?.rawTrackKey, path)
        let media = try await fixture.provider.resolveMedia(track: SourceTrackRef(work: ref, rawTrackKey: path))
        XCTAssertEqual(media.kind, .hls)
        XCTAssertEqual(fixture.server.requests.compactMap(\.path), [directory, path])
        XCTAssertEqual(fixture.server.requests.map(\.endpoint), ["/api/fs/list", "/api/fs/get"])
    }

    func testAngelikaMembershipResponseReportsRestrictionAndOriginalPage() async throws {
        let directory = "English/AngelikaRouge"
        // 2026-10-08 的公开 fs/list 原始响应，HTTP 200 内携带业务 403。
        let response = #"{"code":403,"message":"insufficient membership tier:3","data":{"reason":"tier","required_tier":3}}"#
        let originalPage = try XCTUnwrap(URL(string: "https://asmrmoon.com/English/AngelikaRouge"))
        for status in [200, 403] {
            let fixture = AListFixture(directories: [:], rawResponses: [
                directory: AListFixtureResponse(data: Data(response.utf8), statusCode: status)
            ])
            defer { fixture.close() }
            let failure = ExternalSourceError.accessRestricted(requirement: .membership, sourcePageURL: originalPage)
            await assertFailure(failure) {
                _ = try await fixture.provider.browse(inDirectory: directory, page: 1, pageSize: 60)
            }
            XCTAssertTrue(failure.localizedDescription.contains("会员权限"))
            XCTAssertEqual(fixture.server.requests.map(\.endpoint), ["/api/fs/list"],
                           "权限拒绝立即返回，不继续翻页或解析媒体")
            XCTAssertNil(fixture.server.requests.first?.authorization)
            XCTAssertNil(fixture.server.requests.first?.cookie)
        }
    }

    func testUnicodeAndRemoteFilenamesRoundTripThroughBothAListInstances() async throws {
        let components = [
            "连接符-👩🏽\u{200D}🚀-🏴\u{200D}☠️",
            "非连接符-می\u{200C}روم",
            "变体选择符-✈\u{FE0F}-✈\u{FE0E}",
            "\u{200D}leading-format",
            "\u{0301}leading-combining",
            "肤色和旗帜-👍🏿-🇯🇵-🇨🇳",
            "NFC-caf\u{00E9}",
            "NFD-cafe\u{0301}",
            "中文-日本語-한글-ＡＢＣ１２３-／＼？％",
            "  leading and trailing spaces  ",
            "100%-%2F-%20-#-?-&-+",
            "远端名字-< > : \" | *-trailing."
        ]
        for profile in AListInstanceProfile.all {
            let prefix = profile.requiresLeadingSlash ? "/" : ""
            for directory in components {
                let filename = "  \(directory).m3u8 "
                let rawTrackKey = "\(directory)/\(filename)"
                let fixture = AListFixture(directories: [
                    prefix: [AListFixtureEntry(directory, isDirectory: true)],
                    prefix + directory: [AListFixtureEntry(filename, type: 2)]
                ], profile: profile, media: [
                    prefix + rawTrackKey: AListFixtureMedia("https://media.example.test/stream.m3u8", type: 2)
                ])
                defer { fixture.close() }

                let root = try await fixture.provider.browse(page: 1, pageSize: 60)
                let mount = try XCTUnwrap(root.items.first?.sourceMount)
                assertSamePathBytes(mount.rawWorkKey, directory)
                assertSamePathBytes(mount.sourcePageURL?.path, "/" + directory)
                XCTAssertNil(mount.sourcePageURL?.query)
                XCTAssertNil(mount.sourcePageURL?.fragment)

                let page = try await fixture.provider.browse(inDirectory: mount.rawWorkKey, page: 1, pageSize: 60)
                assertSamePathBytes(page.currentDirectoryWork?.sourceMount?.rawWorkKey, directory)
                let ref = SourceWorkRef(descriptor: fixture.provider.descriptor, rawWorkKey: mount.rawWorkKey)
                let work = try await fixture.provider.fetchWork(ref: ref)
                assertSamePathBytes(work.sourceMount?.sourcePageURL?.path, "/" + directory)
                let tracks = try await fixture.provider.fetchTracks(ref: ref)
                let node = try XCTUnwrap(tracks.first)
                assertSamePathBytes(node.title, filename)
                assertSamePathBytes(node.hash, rawTrackKey)
                assertSamePathBytes(node.sourceTrackMount?.rawTrackKey, rawTrackKey)

                let trackRef = SourceTrackRef(work: ref, rawTrackKey: try XCTUnwrap(node.sourceTrackMount?.rawTrackKey))
                let media = try await fixture.provider.resolveMedia(track: trackRef)
                XCTAssertEqual(media.kind, .hls)
                XCTAssertEqual(fixture.server.requests.map(\.endpoint), ["/api/fs/list", "/api/fs/list", "/api/fs/get"])
                XCTAssertEqual(fixture.server.requests.compactMap(\.path).map { Data($0.utf8) },
                               [prefix, prefix + directory, prefix + rawTrackKey].map { Data($0.utf8) })
                XCTAssertEqual(Set(fixture.server.requests.compactMap(\.host)), [profile.baseURL.host!])
            }
        }
    }

    func testAccessRefusalDoesNotRequireSuccessfulDirectoryPayloadShape() async throws {
        let response = #"{"code":403,"message":"forbidden","data":["not a directory payload"]}"#
        let fixture = AListFixture(directories: [:], rawResponses: [
            "private": AListFixtureResponse(data: Data(response.utf8))
        ])
        defer { fixture.close() }
        let page = try XCTUnwrap(URL(string: "https://asmrmoon.com/private"))
        await assertFailure(.accessRestricted(requirement: .permission, sourcePageURL: page)) {
            _ = try await fixture.provider.browse(inDirectory: "private", page: 1, pageSize: 60)
        }
    }

    func testProtectionAndNetworkFailuresAreNotMembershipRestrictions() async throws {
        let protection = AListFixture(directories: [:], rawResponses: [
            "work": AListFixtureResponse(data: Data("<html>Just a moment</html>".utf8),
                                          statusCode: 403, contentType: "text/html")
        ])
        defer { protection.close() }
        await assertFailure(.blockedByProtection) {
            _ = try await protection.provider.browse(inDirectory: "work", page: 1, pageSize: 60)
        }
        let network = AListFixture(directories: [:], networkError: .timedOut)
        defer { network.close() }
        do {
            _ = try await network.provider.browse(inDirectory: "work", page: 1, pageSize: 60)
            XCTFail("网络超时必须原样暴露")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .timedOut)
            XCTAssertNil(error as? ExternalSourceError)
        }
    }

    func testOtherBusinessFailuresPreserveStatusAndMessageWithoutDecodingData() async throws {
        let response = #"{"code":500,"message":"storage unavailable","data":"not a directory payload"}"#
        let fixture = AListFixture(directories: [:], rawResponses: [
            "work": AListFixtureResponse(data: Data(response.utf8))
        ])
        defer { fixture.close() }
        await assertFailure(.remoteApplicationError(code: 500, message: "storage unavailable")) {
            _ = try await fixture.provider.browse(inDirectory: "work", page: 1, pageSize: 60)
        }
    }

    func testMalformedSuccessReportsEndpointAndFieldInsteadOfEmptyDirectory() async throws {
        let cases = [
            (#"{"code":200,"data":{"content":"wrong type","total":1}}"#, "data.content"),
            (#"{"code":200,"data":{"total":0}}"#, "data.content"),
            (#"{"code":200,"message":"success"}"#, "data"),
            (#"{"code":"200","data":{}}"#, "code")
        ]
        for (response, field) in cases {
            let fixture = AListFixture(directories: [:], rawResponses: [
                "work": AListFixtureResponse(data: Data(response.utf8))
            ])
            defer { fixture.close() }
            await assertFailure(.malformedResponse(endpoint: "api/fs/list", field: field)) {
                _ = try await fixture.provider.browse(inDirectory: "work", page: 1, pageSize: 60)
            }
        }
    }

    func testExplicitNullContentStillRepresentsSuccessfulEmptyDirectory() async throws {
        let response = #"{"code":200,"message":"success","data":{"content":null,"total":0}}"#
        let fixture = AListFixture(directories: [:], rawResponses: [
            "empty": AListFixtureResponse(data: Data(response.utf8))
        ])
        defer { fixture.close() }
        let page = try await fixture.provider.browse(inDirectory: "empty", page: 1, pageSize: 60)
        XCTAssertTrue(page.items.isEmpty)
        XCTAssertNil(page.currentDirectoryWork)
        XCTAssertEqual(page.totalCount, 0)
    }

    func testUnicodeFixStillRejectsActualControlsAndInvalidPathComponents() async throws {
        for filename in ["bad\n.m3u8", "bad\u{0085}.mp3", "bad\u{0000}.mp3", "../escape.mp3",
                         "a/b.mp3", "a/\u{200D}b.mp3", "a\\b.mp3", ".", ".."] {
            let fixture = AListFixture(directories: ["work": [AListFixtureEntry(filename)]])
            defer { fixture.close() }
            let ref = SourceWorkRef(descriptor: fixture.provider.descriptor, rawWorkKey: "work")
            await assertFailure(.invalidResponse) {
                _ = try await fixture.provider.fetchTracks(ref: ref)
            }
            XCTAssertEqual(fixture.server.requests.map(\.endpoint), ["/api/fs/list"])
        }
    }

    func testPathBoundaryChecksRemainByteExactForCombiningCharacters() async throws {
        let fixture = AListFixture(directories: [:])
        defer { fixture.close() }
        let decomposed = SourceWorkRef(descriptor: fixture.provider.descriptor, rawWorkKey: "cafe\u{0301}")
        await assertFailure(.invalidResponse) {
            _ = try await fixture.provider.fetchTracks(inDirectory: "caf\u{00E9}/child", ref: decomposed)
        }
        let work = SourceWorkRef(descriptor: fixture.provider.descriptor, rawWorkKey: "work")
        for path in ["work/../\u{200D}escaped.mp3", "work/./\u{0301}file.mp3", "work//\u{200D}file.mp3"] {
            await assertFailure(.invalidResponse) {
                _ = try await fixture.provider.resolveMedia(track: SourceTrackRef(work: work, rawTrackKey: path))
            }
        }
        XCTAssertTrue(fixture.server.requests.isEmpty)
    }

    func testCanonicallyEquivalentFilesAndLiteralPercentNamesRemainDistinct() async throws {
        let filenames = ["caf\u{00E9}.mp3", "cafe\u{0301}.mp3", "caf%C3%A9.mp3"]
        let fixture = AListFixture(directories: [
            "work": filenames.map { AListFixtureEntry($0, type: 3) }
        ])
        defer { fixture.close() }
        let work = SourceWorkRef(descriptor: fixture.provider.descriptor, rawWorkKey: "work")
        let nodes = try await fixture.provider.fetchTracks(ref: work)
        XCTAssertEqual(nodes.count, filenames.count)
        XCTAssertEqual(Set(nodes.compactMap(\.sourceTrackMount)).count, filenames.count)
        let references = try nodes.map { node in
            SourceTrackRef(work: work, rawTrackKey: try XCTUnwrap(node.sourceTrackMount?.rawTrackKey))
        }
        XCTAssertEqual(Set(references).count, filenames.count)
        XCTAssertEqual(Set(references.map(\.identityKey)).count, filenames.count)
        for reference in references { _ = try await fixture.provider.resolveMedia(track: reference) }
        XCTAssertEqual(Set(fixture.server.requests.dropFirst().compactMap(\.path).map { Data($0.utf8) }),
                       Set(filenames.map { Data("work/\($0)".utf8) }))
    }

    func testCanonicallyEquivalentDirectoriesDoNotSharePendingRequestsOrCache() async throws {
        let nfc = "caf\u{00E9}"
        let nfd = "cafe\u{0301}"
        let fixture = AListFixture(directories: ["": [
            AListFixtureEntry(nfc, isDirectory: true), AListFixtureEntry(nfd, isDirectory: true)
        ]])
        defer { fixture.close() }
        fixture.server.replaceDirectory(nfc, entries: [AListFixtureEntry("nfc.mp3", type: 3)])
        fixture.server.replaceDirectory(nfd, entries: [AListFixtureEntry("nfd.mp3", type: 3)])
        let page = try await fixture.provider.browse(page: 1, pageSize: 60)
        XCTAssertEqual(page.items.count, 2)
        XCTAssertEqual(Set(page.items.compactMap { $0.sourceMount?.identityKey }).count, 2)
        let firstRef = SourceWorkRef(descriptor: fixture.provider.descriptor, rawWorkKey: nfc)
        let secondRef = SourceWorkRef(descriptor: fixture.provider.descriptor, rawWorkKey: nfd)
        async let firstLoad = fixture.provider.fetchTracks(ref: firstRef)
        async let secondLoad = fixture.provider.fetchTracks(ref: secondRef)
        let (first, second) = try await (firstLoad, secondLoad)
        XCTAssertEqual(first.first?.title, "nfc.mp3")
        XCTAssertEqual(second.first?.title, "nfd.mp3")
        let firstAgain = try await fixture.provider.fetchTracks(ref: firstRef)
        let secondAgain = try await fixture.provider.fetchTracks(ref: secondRef)
        XCTAssertEqual(firstAgain, first)
        XCTAssertEqual(secondAgain, second)
        XCTAssertEqual(fixture.server.requests.count, 3)
        XCTAssertEqual(Set(fixture.server.requests.compactMap(\.path).map { Data($0.utf8) }),
                       Set(["", nfc, nfd].map { Data($0.utf8) }))

        fixture.server.replaceDirectory(nfc, entries: [AListFixtureEntry("updated.mp3", type: 3)])
        await fixture.provider.invalidateDirectoryCache()
        let updated = try await fixture.provider.fetchTracks(ref: firstRef)
        let unchanged = try await fixture.provider.fetchTracks(ref: secondRef)
        XCTAssertEqual(updated.first?.title, "updated.mp3")
        XCTAssertEqual(unchanged.first?.title, "nfd.mp3")
        XCTAssertEqual(fixture.server.requests.count, 5)
    }

    func testSearchDeduplicatesOnlyByteIdenticalWorkPaths() async throws {
        let nfc = "caf\u{00E9}"
        let nfd = "cafe\u{0301}"
        let fixture = AListFixture(directories: [:], searchEntries: [
            AListFixtureEntry(nfc, isDirectory: true, parent: "work"),
            AListFixtureEntry(nfd, isDirectory: true, parent: "work"),
            AListFixtureEntry("01.mp3", parent: "work/\(nfc)", type: 3),
            AListFixtureEntry("01.mp3", parent: "work/\(nfd)", type: 3)
        ])
        defer { fixture.close() }
        let page = try await fixture.provider.search(keyword: "caf", page: 1, pageSize: 20)
        XCTAssertEqual(page.items.count, 2)
        XCTAssertEqual(Set(page.items.compactMap { $0.sourceMount?.rawWorkKey }.map { Data($0.utf8) }),
                       Set(["work/\(nfc)", "work/\(nfd)"].map { Data($0.utf8) }))
    }

    func testViewModelNavigatesBetweenCanonicallyEquivalentDirectoryNames() async throws {
        let nfc = "caf\u{00E9}"
        let nfd = "cafe\u{0301}"
        let fixture = AListFixture(directories: ["": [
            AListFixtureEntry(nfc, isDirectory: true), AListFixtureEntry(nfd, isDirectory: true)
        ]])
        defer { fixture.close() }
        fixture.server.replaceDirectory(nfc, entries: [AListFixtureEntry("nfc child", isDirectory: true)])
        fixture.server.replaceDirectory(nfd, entries: [AListFixtureEntry("nfd child", isDirectory: true)])
        let suiteName = "AListUnicodeNavigation.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = ExternalSourcesSettings(defaults: defaults)
        settings.setEnabled(true)
        settings.setSelectedProviderID(fixture.provider.descriptor.identityKey)
        let registry = ExternalSourceRegistry(settings: settings)
        registry.register(fixture.provider)
        let vm = ExternalSourcesViewModel(registry: registry, settings: settings)
        await vm.loadInitialContent()
        XCTAssertEqual(vm.works.count, 2)
        await vm.enterDirectory(nfc)
        XCTAssertNil(vm.error)
        assertSamePathBytes(vm.directoryPath.last, nfc)
        assertSamePathBytes(vm.works.first?.sourceMount?.rawWorkKey, "\(nfc)/nfc child")
        await vm.enterDirectory(nfd)
        XCTAssertNil(vm.error)
        assertSamePathBytes(vm.directoryPath.last, nfd)
        assertSamePathBytes(vm.works.first?.sourceMount?.rawWorkKey, "\(nfd)/nfd child")
        await vm.goToRoot()
        await vm.enterDirectory(nfc)
        assertSamePathBytes(vm.directoryPath.last, nfc)
        assertSamePathBytes(vm.works.first?.sourceMount?.rawWorkKey, "\(nfc)/nfc child")
        XCTAssertEqual(fixture.server.requests.count, 3, "两个不同字节目录分别缓存；返回时复用各自内容")
    }

    private func assertSamePathBytes(_ actual: String?, _ expected: String,
                                     file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(actual.map { Data($0.utf8) }, Data(expected.utf8), file: file, line: line)
    }

    func testDirectoryModificationDateComesFromTheDirectoryEntry() async throws {
        let fixture = AListFixture(directories: ["": [
            AListFixtureEntry("日南", isDirectory: true, modified: "2026-09-25T11:04:54.762Z")
        ]])
        defer { fixture.close() }
        let page = try await fixture.provider.browse(page: 1, pageSize: 60)
        let work = try XCTUnwrap(page.items.first)
        let expected = try XCTUnwrap(work.externalMetadata?.sourceModifiedAt)
        XCTAssertEqual(expected.timeIntervalSince1970, 1_790_334_294.762, accuracy: 0.001)
        XCTAssertNil(work.externalMetadata?.publishedDate)
        XCTAssertEqual(work.externalMetadata?.hasContent, false, "目录日期不打开空详情增强块")
        XCTAssertEqual(work.withLocalID(123).externalMetadata?.sourceModifiedAt, expected)
        let ref = SourceWorkRef(descriptor: fixture.provider.descriptor, rawWorkKey: "/")
        let children = try await fixture.provider.fetchChildWorks(ref: ref)
        let nodes = try await fixture.provider.fetchTracks(ref: ref)
        XCTAssertEqual(children.first?.externalMetadata?.sourceModifiedAt, expected)
        XCTAssertEqual(nodes.first?.sourceModifiedAt, expected)
        XCTAssertEqual(fixture.server.requests.map(\.endpoint), ["/api/fs/list"], "修改时间不额外探测各个目录")
    }

    func testDirectoryModificationDateSupportsRFC3339FractionsAndOffsets() async throws {
        let fixture = AListFixture(directories: ["": [
            AListFixtureEntry("UTC", isDirectory: true, modified: "2026-09-25T11:04:54Z"),
            AListFixtureEntry("Offset", isDirectory: true, modified: "2026-09-25T19:04:54+08:00"),
            AListFixtureEntry("Fraction", isDirectory: true, modified: "2026-09-25T11:04:54.762Z")
        ]])
        defer { fixture.close() }
        let page = try await fixture.provider.browse(page: 1, pageSize: 60)
        let dates = Dictionary(uniqueKeysWithValues: page.items.map { ($0.title, $0.externalMetadata?.sourceModifiedAt) })
        XCTAssertEqual(dates["UTC"] ?? nil, Date(timeIntervalSince1970: 1_790_334_294))
        XCTAssertEqual(dates["Offset"] ?? nil, Date(timeIntervalSince1970: 1_790_334_294))
        let fraction = try XCTUnwrap(dates["Fraction"] ?? nil)
        XCTAssertEqual(fraction.timeIntervalSince1970, 1_790_334_294.762, accuracy: 0.001)
    }

    func testMissingInvalidOrZeroModificationDateStaysUnknown() async throws {
        let response = #"{"code":200,"data":{"content":[{"name":"Missing","is_dir":true,"created":"2026-09-25T11:04:54Z"},{"name":"Invalid","is_dir":true,"modified":"not a date"},{"name":"Zero","is_dir":true,"modified":"0001-01-01T00:00:00Z"},{"name":"file.mp3","is_dir":false,"type":3,"modified":"2026-09-25T11:04:54Z"}],"total":4}}"#
        let fixture = AListFixture(directories: [:], rawResponses: [
            "work": AListFixtureResponse(data: Data(response.utf8))
        ])
        defer { fixture.close() }
        let page = try await fixture.provider.browse(inDirectory: "work", page: 1, pageSize: 60)
        XCTAssertEqual(page.items.count, 3)
        XCTAssertTrue(page.items.allSatisfy { $0.externalMetadata?.sourceModifiedAt == nil })
        XCTAssertNil(page.currentDirectoryWork?.externalMetadata?.sourceModifiedAt,
                     "不借用当前层文件的时间来推算父目录时间")
        let ref = SourceWorkRef(descriptor: fixture.provider.descriptor, rawWorkKey: "work")
        let nodes = try await fixture.provider.fetchTracks(ref: ref)
        XCTAssertTrue(nodes.filter(\.isFolder).allSatisfy { $0.sourceModifiedAt == nil })
    }

    func testSearchDoesNotUseAFileModificationDateForItsParentWork() async throws {
        let fixture = AListFixture(directories: [:], searchEntries: [
            AListFixtureEntry("Folder", isDirectory: true, parent: "root", modified: "2026-09-25T11:04:54Z"),
            AListFixtureEntry("file.mp3", parent: "root/Other", type: 3, modified: "2026-09-25T11:04:54Z")
        ])
        defer { fixture.close() }
        let page = try await fixture.provider.search(keyword: "test", page: 1, pageSize: 20)
        XCTAssertEqual(page.items.first?.externalMetadata?.sourceModifiedAt, Date(timeIntervalSince1970: 1_790_334_294))
        XCTAssertNil(page.items.last?.externalMetadata?.sourceModifiedAt)
        XCTAssertTrue(page.items.allSatisfy { $0.externalMetadata?.publishedDate == nil })
    }

    func testAsmrGayDeclaresMirrorDomainListWithPrimaryFirst() {
        let hosts = AListInstanceProfile.asmrGay.candidateBaseURLs.compactMap(\.host)
        XCTAssertEqual(hosts, [
            "www.asmrgay.com",
            "asmr.gay",
            "www.asmr.pw",
            "www.asmr.date",
            "www.asmrgay.net"
        ])
        XCTAssertEqual(AListInstanceProfile.asmrMoon.candidateBaseURLs.compactMap(\.host), ["asmrmoon.com"])
    }

    func testAsmrGayRotatesPastFailingMirrorsAndSticksToWorkingMirror() async throws {
        let fixture = AListFixture(
            directories: [
                "/": [AListFixtureEntry("同人音声", isDirectory: true)],
                "/同人音声": [AListFixtureEntry("01.mp3", type: 3)],
                "/同人音声/next": [AListFixtureEntry("02.mp3", type: 3)]
            ],
            profile: .asmrGay,
            searchEntries: [AListFixtureEntry("01.mp3", parent: "/同人音声/", type: 3)],
            media: ["/同人音声/01.mp3": AListFixtureMedia()]
        )
        defer { fixture.close() }
        fixture.server.setHostError("www.asmrgay.com", code: .timedOut)
        fixture.server.setHostResponse(
            "asmr.gay",
            response: AListFixtureResponse(
                data: Data("<html>502 Bad Gateway</html>".utf8),
                statusCode: 502,
                contentType: "text/html"
            )
        )

        let rootPage = try await fixture.provider.browse(page: 1, pageSize: 60)
        XCTAssertEqual(rootPage.items.first?.title, "同人音声")
        XCTAssertEqual(rootPage.items.first?.sourceMount?.sourcePageURL?.host, "www.asmr.pw")
        XCTAssertEqual(
            fixture.server.requests.compactMap(\.host),
            ["www.asmrgay.com", "asmr.gay", "www.asmr.pw"]
        )

        // 已连通镜像需保持粘性，后续详情、文件树与直链解析不再重复试探失效域名。
        let ref = SourceWorkRef(descriptor: fixture.provider.descriptor, rawWorkKey: "同人音声")
        let tracks = try await fixture.provider.fetchTracks(ref: ref)
        let trackKey = try XCTUnwrap(tracks.first?.sourceTrackMount?.rawTrackKey)
        let media = try await fixture.provider.resolveMedia(track: SourceTrackRef(work: ref, rawTrackKey: trackKey))
        XCTAssertEqual(media.url.absoluteString, AListFixtureServer.mediaURL)
        XCTAssertEqual(
            fixture.server.requests.suffix(2).compactMap(\.host),
            ["www.asmr.pw", "www.asmr.pw"]
        )

        // 当前镜像后续遭拦截或返回 HTML 错误页时，自动轮换至下一个可用镜像并重新锁定。
        fixture.server.setHostResponse(
            "www.asmr.pw",
            response: AListFixtureResponse(
                data: Data("<html>403 Forbidden</html>".utf8),
                statusCode: 403,
                contentType: "text/html"
            )
        )
        let searchPage = try await fixture.provider.search(keyword: "01", page: 1, pageSize: 20)
        XCTAssertEqual(searchPage.items.first?.sourceMount?.sourcePageURL?.host, "www.asmr.date")
        XCTAssertEqual(
            fixture.server.requests.suffix(2).compactMap(\.host),
            ["www.asmr.pw", "www.asmr.date"]
        )

        let postSwitchRef = SourceWorkRef(descriptor: fixture.provider.descriptor, rawWorkKey: "同人音声/next")
        let work = try await fixture.provider.fetchWork(ref: postSwitchRef)
        XCTAssertEqual(work.sourceMount?.sourcePageURL?.host, "www.asmr.date")
        XCTAssertEqual(fixture.server.requests.last?.host, "www.asmr.date")
    }

    func testAsmrGayDoesNotRotateMirrorsOnBusinessRestrictionOrRemoteError() async throws {
        let restrictionJSON = #"{"code":403,"message":"forbidden","data":{"reason":"permission"}}"#
        let fixture = AListFixture(
            directories: [:],
            profile: .asmrGay,
            rawResponses: [
                "/restricted": AListFixtureResponse(data: Data(restrictionJSON.utf8), statusCode: 403)
            ]
        )
        defer { fixture.close() }

        let expectedPage = try XCTUnwrap(URL(string: "https://www.asmrgay.com/restricted"))
        await assertFailure(.accessRestricted(requirement: .permission, sourcePageURL: expectedPage)) {
            _ = try await fixture.provider.browse(inDirectory: "restricted", page: 1, pageSize: 60)
        }
        XCTAssertEqual(fixture.server.requests.compactMap(\.host), ["www.asmrgay.com"])
    }

    func testDisplayTitleStripsM3U8AndVideoPlayabilitySeparatesUnsupportedContainers() throws {
        let m3u8Node = try TrackNode(type: .video, title: "[日南][2024-02-05]深夜配信.m3u8", hash: "work/a.m3u8")
        XCTAssertEqual(TrackNodeFileStyle.displayTitle(for: m3u8Node), "[日南][2024-02-05]深夜配信")
        XCTAssertEqual(TrackTitleFormatter.displayTitle(from: "[日南]音频.m3u8"), "[日南]音频")
        XCTAssertTrue(m3u8Node.isNativelyPlayableVideoFile)

        for unsupported in ["mkv", "avi", "webm"] {
            let video = try TrackNode(type: .video, title: "clip.\(unsupported)", hash: "work/clip.\(unsupported)")
            XCTAssertTrue(video.isVideoFile)
            XCTAssertFalse(video.isNativelyPlayableVideoFile)
        }
        let mp4Node = try TrackNode(type: .video, title: "clip.mp4", hash: "work/clip.mp4")
        XCTAssertTrue(mp4Node.isNativelyPlayableVideoFile)
    }

    func testExternalAudioDurationParserAndAListEnrichTracksProbeAndCacheDurations() async throws {
        // 构造真实 M4A (ftyp + mdat + moov/mvhd)、FLAC、WAV 与 M3U8 测试字节。
        let m3u8Bytes = Data("#EXTM3U\n#EXTINF:12.5,\nseg1.ts\n#EXTINF:20.0,\nseg2.ts\n#EXT-X-ENDLIST\n".utf8)
        let flacBytes = Self.makeFLACHeader(sampleRate: 48_000, totalSamples: 48_000 * 95)
        let wavBytes = Self.makeWAVHeader(byteRate: 176_400, dataBytes: 176_400 * 42)
        let m4aBytes = Self.makeM4ABytes(timescale: 1_000, durationTicks: 75_000, mdatPayloadLength: 64)

        XCTAssertEqual(ExternalAudioDurationParser.parseFLACDuration(from: flacBytes) ?? 0, 95, accuracy: 0.01)
        XCTAssertEqual(ExternalAudioDurationParser.parseWAVDuration(from: wavBytes, totalFileBytes: wavBytes.count) ?? 0, 42, accuracy: 0.01)

        let fixture = AListFixture(
            directories: [
                "/合集": [
                    AListFixtureEntry("video.m3u8", type: 2),
                    AListFixtureEntry("lossless.flac", type: 3),
                    AListFixtureEntry("track.wav", type: 3, size: wavBytes.count + 176_400 * 42),
                    AListFixtureEntry("voice.m4a", type: 3),
                    AListFixtureEntry("cover.jpg", type: 5)
                ]
            ],
            profile: .asmrGay,
            media: [
                "/合集/video.m3u8": AListFixtureMedia("https://media.example.test/video.m3u8", type: 2),
                "/合集/lossless.flac": AListFixtureMedia("https://media.example.test/lossless.flac", type: 3),
                "/合集/track.wav": AListFixtureMedia("https://media.example.test/track.wav", type: 3),
                "/合集/voice.m4a": AListFixtureMedia("https://media.example.test/voice.m4a", type: 3)
            ],
            mediaPayloads: [
                "https://media.example.test/video.m3u8": m3u8Bytes,
                "https://media.example.test/lossless.flac": flacBytes,
                "https://media.example.test/track.wav": wavBytes,
                "https://media.example.test/voice.m4a": m4aBytes
            ]
        )
        defer { fixture.close() }

        let ref = SourceWorkRef(descriptor: fixture.provider.descriptor, rawWorkKey: "合集")
        let initial = try await fixture.provider.fetchTracks(ref: ref)
        XCTAssertTrue(initial.allSatisfy { $0.duration == nil })

        let enriched = await fixture.provider.enrichTracks(initial, ref: ref)
        let byTitle = Dictionary(uniqueKeysWithValues: enriched.map { ($0.title, $0) })
        XCTAssertEqual(byTitle["video.m3u8"]?.duration ?? 0, 32.5, accuracy: 0.01)
        XCTAssertEqual(byTitle["lossless.flac"]?.duration ?? 0, 95.0, accuracy: 0.01)
        XCTAssertEqual(byTitle["track.wav"]?.duration ?? 0, 42.0, accuracy: 0.01)
        XCTAssertEqual(byTitle["voice.m4a"]?.duration ?? 0, 75.0, accuracy: 0.01)
        XCTAssertNil(byTitle["cover.jpg"]?.duration)

        // 二次请求全部命中本地缓存，不再重复发起 api/fs/get 或媒体探测请求。
        let beforeSecondCount = fixture.server.requests.count
        let cachedPass = await fixture.provider.enrichTracks(initial, ref: ref)
        XCTAssertEqual(fixture.server.requests.count, beforeSecondCount)
        XCTAssertEqual(cachedPass.first { $0.title == "voice.m4a" }?.duration ?? 0, 75.0, accuracy: 0.01)
    }

    func testRainyAsmrAttachesOriginRefererHeadersCleansTitlesAndSortsNewestFirst() async throws {
        let olderFile = "[2026-05-07] 古い配信 05.07_210107 #RPLAY TG@rainingASMR.m4a"
        let middleFile = "[2026-08-08] HENTAI NIGHT 08.08_100019 #Fansly TG@rainingASMR.m4a"
        let newestFile = "[2026-08-22] 最新配信 08.22_200200 #withny TG@rainingASMR.m4a"
        let undatedFile = "no_date_clip.m4a"
        let signedURL = "https://www.rainyasmr.com/p/Fansly/alekirser/file.m4a?sign=abc:1797505704"
        let targetRawKey = "Fansly/alekirser/\(newestFile)"

        let fixture = AListFixture(
            directories: [
                "/Fansly/alekirser": [
                    AListFixtureEntry(olderFile, type: 3, modified: "2026-05-07T12:00:00Z"),
                    AListFixtureEntry(undatedFile, type: 3, modified: "2026-09-01T12:00:00Z"),
                    AListFixtureEntry("2026-Subfolder", isDirectory: true),
                    AListFixtureEntry(middleFile, type: 3, modified: "2026-08-08T12:00:00Z"),
                    AListFixtureEntry(newestFile, type: 3, modified: "2026-08-22T12:00:00Z")
                ]
            ],
            profile: .rainyAsmr,
            media: [
                "/\(targetRawKey)": AListFixtureMedia(signedURL, type: 3)
            ]
        )
        defer { fixture.close() }

        XCTAssertNil(AListInstanceProfile.rainyAsmr.coverBaseURL)
        XCTAssertNil(AListInstanceProfile.rainyAsmr.fallbackCoverURL)
        XCTAssertTrue(fixture.provider.descriptor.capabilities.requiresCustomMediaHeaders)

        let ref = SourceWorkRef(descriptor: fixture.provider.descriptor, rawWorkKey: "Fansly/alekirser")
        let nodes = try await fixture.provider.fetchTracks(ref: ref)

        XCTAssertEqual(nodes.map(\.isFolder), [true, false, false, false, false], "文件夹置顶，文件按日期倒序")
        XCTAssertEqual(nodes.map(\.title), [
            "2026-Subfolder",
            "最新配信 08.22_200200 #withny.m4a",
            "HENTAI NIGHT 08.08_100019 #Fansly.m4a",
            "古い配信 05.07_210107 #RPLAY.m4a",
            undatedFile
        ])
        XCTAssertEqual(nodes[1].sourceTrackMount?.rawTrackKey, targetRawKey, "清洗标题不能破坏真实服务端路径")

        let media = try await fixture.provider.resolveMedia(track: SourceTrackRef(work: ref, rawTrackKey: targetRawKey))
        XCTAssertEqual(media.headers, ["Referer": "https://www.rainyasmr.com/"])
        XCTAssertEqual(media.expiresAt, Date(timeIntervalSince1970: 1_797_505_704))

        // 后台批量探测已禁用，避免并发 api/fs/get 触发站点 429 限流。
        let requestsBeforeEnrich = fixture.server.requests.count
        let enriched = await fixture.provider.enrichTracks(nodes, ref: ref)
        XCTAssertEqual(fixture.server.requests.count, requestsBeforeEnrich)
        XCTAssertEqual(enriched, nodes)

        for req in fixture.server.requests where req.endpoint.hasPrefix("/api/") {
            XCTAssertEqual(req.origin, "https://www.rainyasmr.com")
            XCTAssertEqual(req.referer, "https://www.rainyasmr.com/")
        }
    }

    func testExternalAudioDurationParserForwardsCustomMediaHeaders() async throws {
        let m4aBytes = Self.makeM4ABytes(timescale: 1_000, durationTicks: 48_000, mdatPayloadLength: 64)
        let mediaURL = "https://media.example.test/rainy/track.m4a"
        let fixture = AListFixture(
            directories: [:],
            profile: .rainyAsmr,
            mediaPayloads: [mediaURL: m4aBytes]
        )
        defer { fixture.close() }

        let token = UUID().uuidString
        AListFixtureURLProtocol.fixtures.set(fixture.server, for: token)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AListFixtureURLProtocol.self]
        config.httpAdditionalHeaders = ["X-AList-Fixture": token]
        let session = URLSession(configuration: config)
        defer {
            session.invalidateAndCancel()
            AListFixtureURLProtocol.fixtures.set(nil, for: token)
        }

        let probed = await ExternalAudioDurationParser.probeDuration(
            for: try XCTUnwrap(URL(string: mediaURL)),
            fileExtension: "m4a",
            fileSize: m4aBytes.count,
            headers: ["Referer": "https://www.rainyasmr.com/"],
            session: session
        )
        XCTAssertEqual(probed ?? 0, 48.0, accuracy: 0.01)
        let getRequests = fixture.server.requests.filter { $0.method == "GET" }
        XCTAssertFalse(getRequests.isEmpty)
        XCTAssertTrue(getRequests.allSatisfy { $0.referer == "https://www.rainyasmr.com/" })
    }

    func testDirectoryPaginationSlicesLargeFileListKeepsFullQueueAndHidesResultCount() async throws {
        let entries = (1...45).map { AListFixtureEntry(String(format: "%02d_track.m4a", $0), type: 3) }
        let fixture = AListFixture(
            directories: [
                "/": [AListFixtureEntry("作者合集", isDirectory: true)],
                "/作者合集": entries
            ],
            profile: .asmrGay
        )
        defer { fixture.close() }
        let suiteName = "AListSourceProviderTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = ExternalSourcesSettings(defaults: defaults)
        settings.setEnabled(true)
        settings.setSelectedProviderID(fixture.provider.descriptor.identityKey)
        let registry = ExternalSourceRegistry(settings: settings)
        registry.register(fixture.provider)
        let vm = ExternalSourcesViewModel(registry: registry, settings: settings)

        await vm.loadInitialContent()
        XCTAssertFalse(vm.showsResultCountLabel, "网盘目录浏览不展示部数统计")

        await vm.openDirectoryInline("作者合集")
        for _ in 0..<120 where vm.isLoadingDirectoryNodes || vm.inlineDirectoryFiles.isEmpty {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertFalse(vm.showsResultCountLabel, "仅含文件的目录不能显示 0 部")
        XCTAssertEqual(vm.effectivePaginationTotalCount(hidingSubtitles: false), 45)
        XCTAssertEqual(vm.effectiveTotalPages(hidingSubtitles: false), 3)
        XCTAssertTrue(vm.effectiveAllowsPageSizeSelection())

        let page1Files = vm.directoryFilesForCurrentPage(hidingSubtitles: false)
        XCTAssertEqual(page1Files.count, 20)
        XCTAssertEqual(page1Files.first?.title, "01_track.m4a")
        XCTAssertEqual(page1Files.last?.title, "20_track.m4a")

        // 第 1 页点击末轨起播时，队列必须仍包含整目录全部 45 首以保证跨页连播。
        let lastOnPage1 = try XCTUnwrap(page1Files.last)
        let queue = try XCTUnwrap(vm.inlinePlaybackQueue(for: lastOnPage1))
        XCTAssertEqual(queue.tracks.count, 45)
        XCTAssertEqual(queue.startIndex, 19)

        await vm.load(page: 3)
        let page3Files = vm.directoryFilesForCurrentPage(hidingSubtitles: false)
        XCTAssertEqual(page3Files.count, 5)
        XCTAssertEqual(page3Files.first?.title, "41_track.m4a")

        // 网盘关键词搜索结果恢复显示「部数」统计。
        await vm.submit(keyword: "01")
        XCTAssertTrue(vm.showsResultCountLabel)
    }

    func testRainyAsmrDirectoryPaginationSlicesNewestFirstAndRespectsPageSizeChange() async throws {
        let entries = (1...45).map { day in
            let date = String(format: "2026-%02d-%02d", ((day - 1) / 28) + 1, ((day - 1) % 28) + 1)
            return AListFixtureEntry("[\(date)] 录播 \(day) TG@rainingASMR.m4a", type: 3)
        }
        let fixture = AListFixture(
            directories: [
                "/": [AListFixtureEntry("RPLAY", isDirectory: true)],
                "/RPLAY": [AListFixtureEntry("Arin", isDirectory: true)],
                "/RPLAY/Arin": entries
            ],
            profile: .rainyAsmr
        )
        defer { fixture.close() }
        let suiteName = "AListSourceProviderTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = ExternalSourcesSettings(defaults: defaults)
        settings.setEnabled(true)
        settings.setSelectedProviderID(fixture.provider.descriptor.identityKey)
        let registry = ExternalSourceRegistry(settings: settings)
        registry.register(fixture.provider)
        let vm = ExternalSourcesViewModel(registry: registry, settings: settings)

        await vm.loadInitialContent()
        await vm.openDirectoryInline("RPLAY/Arin")
        for _ in 0..<120 where vm.isLoadingDirectoryNodes || vm.inlineDirectoryFiles.isEmpty {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertEqual(vm.effectivePaginationTotalCount(hidingSubtitles: false), 45)
        XCTAssertEqual(vm.effectiveTotalPages(hidingSubtitles: false), 3)

        let page1 = vm.directoryFilesForCurrentPage(hidingSubtitles: false)
        XCTAssertEqual(page1.count, 20)
        XCTAssertEqual(page1.first?.title, "录播 45.m4a")
        XCTAssertEqual(page1.last?.title, "录播 26.m4a")

        vm.pageSize = 30
        await vm.load(page: 2)
        XCTAssertEqual(vm.effectiveTotalPages(hidingSubtitles: false), 2)
        let page2 = vm.directoryFilesForCurrentPage(hidingSubtitles: false)
        XCTAssertEqual(page2.count, 15)
        XCTAssertEqual(page2.first?.title, "录播 15.m4a")
        XCTAssertEqual(page2.last?.title, "录播 1.m4a")
    }

    func testSearchPaginatesLocallyWhenServerIgnoresPerPageAndRateLimitSurfacesFriendlyError() async throws {
        let searchHits = (1...45).map { idx in
            AListFixtureEntry("Creator \(idx)", isDirectory: true, parent: "/RPLAY")
        }
        let searchFixture = AListFixture(directories: [:], profile: .rainyAsmr, searchEntries: searchHits)
        defer { searchFixture.close() }

        let p1 = try await searchFixture.provider.search(keyword: "Creator", page: 1, pageSize: 20)
        XCTAssertEqual(p1.items.count, 20)
        XCTAssertEqual(p1.totalPages, 3)

        let p3 = try await searchFixture.provider.search(keyword: "Creator", page: 3, pageSize: 20)
        XCTAssertEqual(p3.items.count, 5)

        let http429 = AListFixture(
            directories: [:],
            profile: .rainyAsmr,
            rawResponses: [
                "/limited": AListFixtureResponse(
                    data: Data("<html>429 Too Many Requests</html>".utf8),
                    statusCode: 429,
                    contentType: "text/html",
                    extraHeaders: ["Retry-After": "12"]
                ),
                "/json-limited": AListFixtureResponse(
                    data: Data(#"{"code":429,"message":"too many requests"}"#.utf8),
                    statusCode: 200,
                    contentType: "application/json"
                )
            ]
        )
        defer { http429.close() }
        await assertFailure(.rateLimited(retryAfterSeconds: 12)) {
            _ = try await http429.provider.browse(inDirectory: "limited", page: 1, pageSize: 20)
        }
        await assertFailure(.rateLimited(retryAfterSeconds: nil)) {
            _ = try await http429.provider.browse(inDirectory: "json-limited", page: 1, pageSize: 20)
        }
    }

    func testResolveMediaFallsBackToSignedDirectProxyURLWhenRawURLIsMissing() async throws {
        let trackPath = "Fansly/alekirser/[2026-08-08] 标题 #Fansly TG@rainingASMR.m4a"
        let getResponse = #"{"code":200,"message":"success","data":{"name":"track.m4a","size":123,"type":3,"raw_url":"","sign":"tok123:1797505704"}}"#
        let fixture = AListFixture(
            directories: [:],
            profile: .rainyAsmr,
            rawResponses: [
                "/\(trackPath)": AListFixtureResponse(data: Data(getResponse.utf8))
            ]
        )
        defer { fixture.close() }

        let ref = SourceWorkRef(descriptor: fixture.provider.descriptor, rawWorkKey: "Fansly/alekirser")
        let media = try await fixture.provider.resolveMedia(track: SourceTrackRef(work: ref, rawTrackKey: trackPath))
        XCTAssertEqual(media.url.scheme, "https")
        XCTAssertEqual(media.url.host, "www.rainyasmr.com")
        XCTAssertTrue(media.url.path.hasPrefix("/d/Fansly/alekirser/"))
        XCTAssertEqual(media.expiresAt, Date(timeIntervalSince1970: 1_797_505_704))
    }

    func testExternalAudioDurationParserHandlesExtended64BitBoxOverflowAndEdgeHeaders() {
        // 先放一个 16 字节的 free 原子使 cursor > 0，再放 64 位扩展长度为 Int.max 的原子，验证溢出保护不崩溃。
        var payload = Data([
            0x00, 0x00, 0x00, 0x10, 0x66, 0x72, 0x65, 0x65,
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
        ])
        let maxInt64 = UInt64(Int.max)
        let hi = UInt32((maxInt64 >> 32) & 0xFFFF_FFFF)
        let lo = UInt32(maxInt64 & 0xFFFF_FFFF)
        payload.append(contentsOf: [0x00, 0x00, 0x00, 0x01, 0x73, 0x6B, 0x69, 0x70])
        payload.append(contentsOf: [
            UInt8((hi >> 24) & 0xFF), UInt8((hi >> 16) & 0xFF), UInt8((hi >> 8) & 0xFF), UInt8(hi & 0xFF),
            UInt8((lo >> 24) & 0xFF), UInt8((lo >> 16) & 0xFF), UInt8((lo >> 8) & 0xFF), UInt8(lo & 0xFF)
        ])
        XCTAssertNil(ExternalAudioDurationParser.parseMVHDDuration(fromMoovPayload: payload))
    }

    func testExternalAudioDurationParserExtractsOggOpusAndVorbisDurationsViaHTTPAndLocalFile() async throws {
        XCTAssertTrue(ExternalAudioDurationParser.supportsExtension("opus"))
        XCTAssertTrue(ExternalAudioDurationParser.supportsExtension("ogg"))

        let serial: UInt32 = 0x11223344
        let opusPayload = Self.makeOpusOggBytes(
            serialNumber: serial,
            preSkip: 312,
            finalGranule: 66_886_332,
            includeTrailingUnsetPage: true,
            includeFalseCaptureWithWrongSerial: true
        )
        let direct = ExternalAudioDurationParser.parseOggDuration(
            head: opusPayload.prefix(4_096),
            tail: opusPayload.suffix(16_384)
        )
        let expectedOpus = Double(66_886_332 - 312) / 48_000.0
        XCTAssertEqual(try XCTUnwrap(direct), expectedOpus, accuracy: 0.001)

        let vorbisPayload = Self.makeVorbisOggBytes(
            serialNumber: 0x55667788,
            sampleRate: 44_100,
            finalGranule: 44_100 * 600
        )
        let vorbisSeconds = ExternalAudioDurationParser.parseOggDuration(head: vorbisPayload, tail: vorbisPayload)
        XCTAssertEqual(try XCTUnwrap(vorbisSeconds), 600.0, accuracy: 0.001)

        let opusURL = "https://www.rainyasmr.com/media/a_j41.opus"
        let fixture = AListFixture(
            directories: [:],
            profile: .rainyAsmr,
            mediaPayloads: [opusURL: opusPayload]
        )
        defer { fixture.close() }

        let url = try XCTUnwrap(URL(string: opusURL))
        let probedKnownSize = await ExternalAudioDurationParser.probeDuration(
            for: url,
            fileExtension: "opus",
            fileSize: opusPayload.count,
            headers: [:],
            session: fixture.session
        )
        XCTAssertEqual(try XCTUnwrap(probedKnownSize), expectedOpus, accuracy: 0.001)

        let probedUnknownSize = await ExternalAudioDurationParser.probeDuration(
            for: url,
            fileExtension: "opus",
            fileSize: nil,
            headers: [:],
            session: fixture.session
        )
        XCTAssertEqual(try XCTUnwrap(probedUnknownSize), expectedOpus, accuracy: 0.001)

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("neiro-ogg-test-\(UUID().uuidString).opus")
        try opusPayload.write(to: tempURL)
        defer { try? FileManager.default.removeItem(at: tempURL) }
        let localDuration = ExternalAudioDurationParser.probeLocalFileDuration(at: tempURL)
        XCTAssertEqual(try XCTUnwrap(localDuration), expectedOpus, accuracy: 0.001)
    }

    private static func makeOggPage(
        serialNumber: UInt32,
        sequenceNumber: UInt32,
        headerType: UInt8,
        granule: Int64,
        payload: Data
    ) -> Data {
        var page = Data("OggS".utf8)
        page.append(0x00)
        page.append(headerType)
        let granuleBits = UInt64(bitPattern: granule)
        for shift in 0..<8 {
            page.append(UInt8((granuleBits >> (shift * 8)) & 0xFF))
        }
        func appendLE32(_ v: UInt32) {
            page.append(contentsOf: [
                UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)
            ])
        }
        appendLE32(serialNumber)
        appendLE32(sequenceNumber)
        appendLE32(0)
        var segments: [UInt8] = []
        var remaining = payload.count
        while remaining >= 255 {
            segments.append(255)
            remaining -= 255
        }
        segments.append(UInt8(remaining))
        page.append(UInt8(segments.count))
        page.append(contentsOf: segments)
        page.append(payload)
        return page
    }

    private static func makeOpusOggBytes(
        serialNumber: UInt32,
        preSkip: UInt16,
        finalGranule: Int64,
        includeTrailingUnsetPage: Bool = false,
        includeFalseCaptureWithWrongSerial: Bool = false
    ) -> Data {
        var opusHead = Data("OpusHead".utf8)
        opusHead.append(1) // version
        opusHead.append(2) // channels
        opusHead.append(contentsOf: [UInt8(preSkip & 0xFF), UInt8((preSkip >> 8) & 0xFF)])
        opusHead.append(contentsOf: [0x80, 0xBB, 0x00, 0x00]) // 48000 input sample rate
        opusHead.append(contentsOf: [0, 0, 0])

        var data = makeOggPage(serialNumber: serialNumber, sequenceNumber: 0, headerType: 0x02, granule: 0, payload: opusHead)
        data.append(makeOggPage(serialNumber: serialNumber, sequenceNumber: 1, headerType: 0x00, granule: 47_520,
                                payload: Data(repeating: 0x11, count: 24_000)))
        data.append(makeOggPage(serialNumber: serialNumber, sequenceNumber: 2, headerType: 0x04, granule: finalGranule,
                                payload: Data(repeating: 0x22, count: 120)))
        if includeFalseCaptureWithWrongSerial {
            let decoy = makeOggPage(serialNumber: serialNumber ^ 0xFF, sequenceNumber: 9, headerType: 0x00, granule: 999_999_999,
                                    payload: Data([0x01, 0x02]))
            data.append(decoy)
        }
        if includeTrailingUnsetPage {
            let unset = makeOggPage(serialNumber: serialNumber, sequenceNumber: 3, headerType: 0x01, granule: -1,
                                    payload: Data([0x33, 0x44]))
            data.append(unset)
        }
        return data
    }

    private static func makeVorbisOggBytes(serialNumber: UInt32, sampleRate: UInt32, finalGranule: Int64) -> Data {
        var vorbisHead = Data([0x01])
        vorbisHead.append(contentsOf: "vorbis".utf8)
        vorbisHead.append(contentsOf: [0, 0, 0, 0]) // version 0
        vorbisHead.append(2) // channels
        vorbisHead.append(contentsOf: [
            UInt8(sampleRate & 0xFF),
            UInt8((sampleRate >> 8) & 0xFF),
            UInt8((sampleRate >> 16) & 0xFF),
            UInt8((sampleRate >> 24) & 0xFF)
        ])
        vorbisHead.append(contentsOf: [UInt8](repeating: 0, count: 14))
        var data = makeOggPage(serialNumber: serialNumber, sequenceNumber: 0, headerType: 0x02, granule: 0, payload: vorbisHead)
        data.append(makeOggPage(serialNumber: serialNumber, sequenceNumber: 1, headerType: 0x04, granule: finalGranule,
                                payload: Data(repeating: 0x55, count: 64)))
        return data
    }

    private static func makeFLACHeader(sampleRate: UInt32, totalSamples: UInt64) -> Data {
        var bytes = [UInt8](repeating: 0, count: 42)
        bytes[0] = 0x66; bytes[1] = 0x4C; bytes[2] = 0x61; bytes[3] = 0x43 // fLaC
        bytes[4] = 0x80 // last metadata block + STREAMINFO(0)
        bytes[7] = 34   // length = 34
        bytes[18] = UInt8((sampleRate >> 12) & 0xFF)
        bytes[19] = UInt8((sampleRate >> 4) & 0xFF)
        bytes[20] = UInt8((sampleRate & 0x0F) << 4)
        bytes[21] = UInt8((totalSamples >> 32) & 0x0F)
        bytes[22] = UInt8((totalSamples >> 24) & 0xFF)
        bytes[23] = UInt8((totalSamples >> 16) & 0xFF)
        bytes[24] = UInt8((totalSamples >> 8) & 0xFF)
        bytes[25] = UInt8(totalSamples & 0xFF)
        return Data(bytes)
    }

    private static func makeWAVHeader(byteRate: UInt32, dataBytes: UInt32) -> Data {
        var data = Data()
        func appendBE(_ s: String) { data.append(contentsOf: s.utf8) }
        func appendLE32(_ v: UInt32) {
            data.append(contentsOf: [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)])
        }
        appendBE("RIFF"); appendLE32(36 + dataBytes); appendBE("WAVE")
        appendBE("fmt "); appendLE32(16)
        data.append(contentsOf: [1, 0, 2, 0]) // PCM, stereo
        appendLE32(44_100)
        appendLE32(byteRate)
        data.append(contentsOf: [4, 0, 16, 0])
        appendBE("data"); appendLE32(dataBytes)
        return data
    }

    private static func makeM4ABytes(timescale: UInt32, durationTicks: UInt32, mdatPayloadLength: Int) -> Data {
        func box(_ type: String, payload: Data) -> Data {
            var out = Data()
            let total = UInt32(8 + payload.count)
            out.append(contentsOf: [UInt8((total >> 24) & 0xFF), UInt8((total >> 16) & 0xFF), UInt8((total >> 8) & 0xFF), UInt8(total & 0xFF)])
            out.append(contentsOf: type.utf8)
            out.append(payload)
            return out
        }
        func be32(_ v: UInt32) -> [UInt8] {
            [UInt8((v >> 24) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
        }
        let ftyp = box("ftyp", payload: Data("M4A \0\0\0\0".utf8))
        let mdat = box("mdat", payload: Data(repeating: 0, count: mdatPayloadLength))
        var mvhdPayload = Data([0, 0, 0, 0]) // version 0 + flags
        mvhdPayload.append(contentsOf: [0, 0, 0, 0, 0, 0, 0, 0]) // ctime, mtime
        mvhdPayload.append(contentsOf: be32(timescale))
        mvhdPayload.append(contentsOf: be32(durationTicks))
        let mvhd = box("mvhd", payload: mvhdPayload)
        let moov = box("moov", payload: mvhd)
        return ftyp + mdat + moov
    }

    private func assertFailure(_ expected: ExternalSourceError,
                               file: StaticString = #filePath, line: UInt = #line,
                               operation: () async throws -> Void) async {
        do {
            try await operation()
            XCTFail("请求应失败", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? ExternalSourceError, expected, file: file, line: line)
        }
    }
}

private struct AListFixtureEntry: Sendable {
    let name: String
    let isDirectory: Bool
    let parent: String?
    let type: Int
    let modified: String?
    let size: Int

    init(_ name: String, isDirectory: Bool = false, parent: String? = nil, type: Int = 0, modified: String? = nil, size: Int = 123) {
        self.name = name
        self.isDirectory = isDirectory
        self.parent = parent
        self.type = isDirectory ? 1 : type
        self.modified = modified
        self.size = size
    }

    var json: [String: Any] {
        var value: [String: Any] = ["name": name, "is_dir": isDirectory,
                                    "type": type, "size": size]
        if let parent { value["parent"] = parent }
        if let modified { value["modified"] = modified }
        return value
    }
}

private struct AListFixtureMedia: Sendable {
    let url: String
    let type: Int?

    init(_ url: String = AListFixtureServer.mediaURL, type: Int? = nil) {
        self.url = url
        self.type = type
    }

    var json: [String: Any] {
        var value: [String: Any] = ["raw_url": url]
        if let type { value["type"] = type }
        return value
    }
}

private struct AListFixtureResponse: Sendable {
    let data: Data
    var statusCode: Int = 200
    var contentType: String = "application/json"
    var extraHeaders: [String: String] = [:]
}

private struct AListFixture {
    let server: AListFixtureServer
    let provider: AListSourceProvider
    let session: URLSession
    private let token: String

    init(directories: [String: [AListFixtureEntry]], profile: AListInstanceProfile = .asmrMoon,
         searchEntries: [AListFixtureEntry] = [], failOnceOnPage: Int? = nil,
         repeatsFirstPage: Bool = false, media: [String: AListFixtureMedia] = [:],
         rawResponses: [String: AListFixtureResponse] = [:], networkError: URLError.Code? = nil,
         mediaPayloads: [String: Data] = [:]) {
        let server = AListFixtureServer(directories: directories, searchEntries: searchEntries,
                                       failOnceOnPage: failOnceOnPage, repeatsFirstPage: repeatsFirstPage,
                                       media: media, rawResponses: rawResponses, networkError: networkError,
                                       mediaPayloads: mediaPayloads)
        self.server = server
        token = UUID().uuidString
        AListFixtureURLProtocol.fixtures.set(server, for: token)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AListFixtureURLProtocol.self]
        config.httpAdditionalHeaders = ["X-AList-Fixture": token]
        config.httpCookieStorage = nil
        session = URLSession(configuration: config)
        provider = AListSourceProvider(profile: profile, session: session)
    }

    func close() {
        session.invalidateAndCancel()
        AListFixtureURLProtocol.fixtures.set(nil, for: token)
    }
}

private final class AListFixtureServer: @unchecked Sendable {
    struct Request: Sendable {
        let endpoint: String
        let host: String?
        let path: String?
        let page: Int?
        let pageSize: Int?
        let method: String?
        let authorization: String?
        let cookie: String?
        let origin: String?
        let referer: String?
        let userAgent: String?
        let password: String?
    }

    static let mediaURL = "https://media.example.test/track.mp3"
    private let lock = NSLock()
    private var directories: [Data: [AListFixtureEntry]]
    private let searchEntries: [AListFixtureEntry]
    private var failOnceOnPage: Int?
    private let repeatsFirstPage: Bool
    private let media: [Data: AListFixtureMedia]
    private let rawResponses: [Data: AListFixtureResponse]
    private let mediaPayloads: [String: Data]
    private let networkError: URLError.Code?
    private var hostNetworkErrors: [String: URLError.Code] = [:]
    private var hostResponses: [String: AListFixtureResponse] = [:]
    private var requestLog: [Request] = []

    init(directories: [String: [AListFixtureEntry]], searchEntries: [AListFixtureEntry],
         failOnceOnPage: Int?, repeatsFirstPage: Bool, media: [String: AListFixtureMedia],
         rawResponses: [String: AListFixtureResponse], networkError: URLError.Code?,
         mediaPayloads: [String: Data] = [:]) {
        self.directories = Dictionary(uniqueKeysWithValues: directories.map { (Data($0.key.utf8), $0.value) })
        self.searchEntries = searchEntries
        self.failOnceOnPage = failOnceOnPage
        self.repeatsFirstPage = repeatsFirstPage
        self.media = Dictionary(uniqueKeysWithValues: media.map { (Data($0.key.utf8), $0.value) })
        self.rawResponses = Dictionary(uniqueKeysWithValues: rawResponses.map { (Data($0.key.utf8), $0.value) })
        self.mediaPayloads = mediaPayloads
        self.networkError = networkError
    }

    var requests: [Request] {
        lock.lock()
        defer { lock.unlock() }
        return requestLog
    }

    func replaceDirectory(_ path: String, entries: [AListFixtureEntry]) {
        lock.lock()
        defer { lock.unlock() }
        directories[Data(path.utf8)] = entries
    }

    func setHostError(_ host: String, code: URLError.Code?) {
        lock.lock()
        defer { lock.unlock() }
        let key = host.lowercased()
        hostNetworkErrors[key] = code
        if code != nil { hostResponses.removeValue(forKey: key) }
    }

    func setHostResponse(_ host: String, response: AListFixtureResponse?) {
        lock.lock()
        defer { lock.unlock() }
        let key = host.lowercased()
        hostResponses[key] = response
        if response != nil { hostNetworkErrors.removeValue(forKey: key) }
    }

    func response(to request: URLRequest) throws -> AListFixtureResponse {
        guard let url = request.url else { throw URLError(.badURL) }
        if request.httpMethod == "GET" {
            lock.lock()
            requestLog.append(Request(endpoint: url.path, host: url.host, path: nil,
                                      page: nil, pageSize: nil, method: request.httpMethod,
                                      authorization: request.value(forHTTPHeaderField: "Authorization"),
                                      cookie: request.value(forHTTPHeaderField: "Cookie"),
                                      origin: request.value(forHTTPHeaderField: "Origin"),
                                      referer: request.value(forHTTPHeaderField: "Referer"),
                                      userAgent: request.value(forHTTPHeaderField: "User-Agent"),
                                      password: nil))
            lock.unlock()
            guard let fullData = mediaPayloads[url.absoluteString] else { throw URLError(.unsupportedURL) }
            if let rangeHeader = request.value(forHTTPHeaderField: "Range"),
               rangeHeader.hasPrefix("bytes=") {
                let bounds = rangeHeader.dropFirst("bytes=".count).split(separator: "-", omittingEmptySubsequences: false)
                if bounds.count == 2,
                   let start = Int(bounds[0]), start >= 0, start < fullData.count {
                    let end = bounds[1].isEmpty ? (fullData.count - 1) : min(fullData.count - 1, Int(bounds[1]) ?? (fullData.count - 1))
                    if end >= start {
                        let slice = fullData[start...end]
                        return AListFixtureResponse(
                            data: Data(slice),
                            statusCode: 206,
                            contentType: "application/octet-stream",
                            extraHeaders: ["Content-Range": "bytes \(start)-\(end)/\(fullData.count)"]
                        )
                    }
                }
            }
            return AListFixtureResponse(data: fullData, statusCode: 200, contentType: "application/octet-stream")
        }
        let body = try Self.body(of: request)
        let path = body["path"] as? String
        let page = body["page"] as? Int
        let pageSize = body["per_page"] as? Int
        lock.lock()
        defer { lock.unlock() }
        requestLog.append(Request(endpoint: url.path, host: url.host, path: path,
                                  page: page, pageSize: pageSize, method: request.httpMethod,
                                  authorization: request.value(forHTTPHeaderField: "Authorization"),
                                  cookie: request.value(forHTTPHeaderField: "Cookie"),
                                  origin: request.value(forHTTPHeaderField: "Origin"),
                                  referer: request.value(forHTTPHeaderField: "Referer"),
                                  userAgent: request.value(forHTTPHeaderField: "User-Agent"),
                                  password: body["password"] as? String))
        if let networkError { throw URLError(networkError) }
        if let hostKey = url.host?.lowercased() {
            if let hostError = hostNetworkErrors[hostKey] { throw URLError(hostError) }
            if let hostResponse = hostResponses[hostKey] { return hostResponse }
        }
        if let response = rawResponses[Data((path ?? url.path).utf8)] { return response }
        let payload: [String: Any]
        switch url.path {
        case "/api/fs/list":
            guard let path, let page, let pageSize, page > 0, pageSize > 0,
                  let entries = directories[Data(path.utf8)] else { throw URLError(.badServerResponse) }
            if failOnceOnPage == page {
                failOnceOnPage = nil
                return try AListFixtureResponse(data: JSONSerialization.data(withJSONObject: [
                    "code": 500, "message": "fixture failure", "data": NSNull()
                ]))
            }
            let offset = ((repeatsFirstPage ? 1 : page) - 1) * pageSize
            payload = ["content": entries.dropFirst(offset).prefix(pageSize).map(\.json),
                       "total": entries.count]
        case "/api/fs/get":
            guard let path else { throw URLError(.badServerResponse) }
            payload = (media[Data(path.utf8)] ?? AListFixtureMedia()).json
        case "/api/fs/search":
            payload = ["content": searchEntries.map(\.json), "total": searchEntries.count]
        default:
            throw URLError(.unsupportedURL)
        }
        return try AListFixtureResponse(data: JSONSerialization.data(withJSONObject: ["code": 200, "data": payload]))
    }

    private static func body(of request: URLRequest) throws -> [String: Any] {
        let data: Data
        if let body = request.httpBody {
            data = body
        } else if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var body = Data()
            var buffer = [UInt8](repeating: 0, count: 1024)
            while true {
                let count = stream.read(&buffer, maxLength: 1024)
                guard count >= 0 else { throw URLError(.cannotDecodeRawData) }
                if count == 0 { break }
                body.append(contentsOf: buffer.prefix(count))
            }
            data = body
        } else {
            throw URLError(.badServerResponse)
        }
        guard let body = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw URLError(.cannotDecodeContentData)
        }
        return body
    }
}

private final class AListFixtureRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: AListFixtureServer] = [:]

    func set(_ fixture: AListFixtureServer?, for token: String) {
        lock.lock()
        defer { lock.unlock() }
        storage[token] = fixture
    }

    func fixture(for token: String) -> AListFixtureServer? {
        lock.lock()
        defer { lock.unlock() }
        return storage[token]
    }
}

private final class AListFixtureURLProtocol: URLProtocol, @unchecked Sendable {
    static let fixtures = AListFixtureRegistry()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            guard let token = request.value(forHTTPHeaderField: "X-AList-Fixture"),
                  let fixture = Self.fixtures.fixture(for: token),
                  let url = request.url else {
                throw URLError(.resourceUnavailable)
            }
            let result = try fixture.response(to: request)
            var headers = ["Content-Type": result.contentType]
            for (k, v) in result.extraHeaders { headers[k] = v }
            guard let response = HTTPURLResponse(url: url, statusCode: result.statusCode, httpVersion: nil,
                                                 headerFields: headers) else {
                throw URLError(.badServerResponse)
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: result.data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
