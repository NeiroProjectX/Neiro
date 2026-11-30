import XCTest
@testable import Neiro

/// 目录型外源（AList）的文件树播放链路契约。
/// 详情页把「点击音频」交给 `playbackQueue`，一旦内部路径与轨道表不一致就会弹
/// 「无法播放所选音轨」；这里驱动真实 VM，验证目录发布、按需解析及完整队列。
@MainActor
final class ExternalPlaybackQueueTests: XCTestCase {

    private let workKey = "中文音声/黧落大总攻"
    private let trackURLBase = "https://mooncdn.example.test/media"

    // MARK: - 播放队列

    func testTappingAudioInFlatDirectoryBuildsQueue() async throws {
        let (vm, works) = try await makeLoadedViewModel(trackCount: 3)
        let requested = try XCTUnwrap(TrackNode.node(at: [1], in: vm.tracks))
        let queue = try XCTUnwrap(vm.playbackQueue(at: [1], requested: requested,
                                                   formatOrder: TrackSelectionPolicy.defaultAudioFormats),
                                  "同目录音频必须构出队列")
        XCTAssertEqual(queue.tracks.count, 3, "整个目录的音频都进入队列")
        XCTAssertEqual(queue.startIndex, 1, "从被点击的那一条开始")
        XCTAssertEqual(works.count, 3)
    }

    func testEveryAudioRowBuildsQueue() async throws {
        let (vm, _) = try await makeLoadedViewModel(trackCount: 4)
        for index in 0..<4 {
            let requested = try XCTUnwrap(TrackNode.node(at: [index], in: vm.tracks))
            let queue = vm.playbackQueue(at: [index], requested: requested,
                                         formatOrder: TrackSelectionPolicy.defaultAudioFormats)
            XCTAssertNotNil(queue, "第 \(index) 条音频必须可播放")
            XCTAssertEqual(queue?.startIndex, index)
        }
    }

    func testFirstAndRepeatedTapsKeepOneCompleteSiblingQueue() async throws {
        let (vm, _) = try await makeLoadedViewModel(trackCount: 3)
        for index in [1, 1, 0, 2] {
            let path = [index]
            let node = try XCTUnwrap(TrackNode.node(at: path, in: vm.tracks))
            let prepared = await vm.prepareForPlayback(at: path, node: node)
            XCTAssertTrue(prepared)
            let current = try XCTUnwrap(TrackNode.node(at: path, in: vm.tracks))
            let queue = try XCTUnwrap(vm.playbackQueue(at: path, requested: current,
                                                       formatOrder: TrackSelectionPolicy.defaultAudioFormats))
            XCTAssertEqual(queue.tracks.map(\.title), ["01.mp3", "02.mp3", "03.mp3"])
            XCTAssertEqual(queue.startIndex, index)
            XCTAssertEqual(vm.audioTracks.count, 3)
        }
    }

    func testConcurrentLazyDirectoryTapsKeepSelectedVersionsWithoutResolvingMedia() async throws {
        let children = try ["01.mp3", "01.wav", "02.mp3", "02.wav"].map { try pendingAudio($0) }
        let provider = try controlledProvider(root: [folder("versions")],
                                               directories: ["versions": children])
        let vm = try makeViewModel(provider: provider)
        await vm.load()
        XCTAssertNil(vm.error, "只有子目录的作品仍应正常打开")
        await vm.fillDirectory(at: [0])
        let path = [0, 1]
        let node = try XCTUnwrap(TrackNode.node(at: path, in: vm.tracks))
        let first = Task { @MainActor in
            await vm.prepareForPlayback(at: path, node: node, formatOrder: ["wav", "mp3"])
        }
        let second = Task { @MainActor in
            await vm.prepareForPlayback(at: path, node: node, formatOrder: ["wav", "mp3"])
        }
        let firstPrepared = await first.value
        let secondPrepared = await second.value
        XCTAssertTrue(firstPrepared)
        XCTAssertTrue(secondPrepared)
        let current = try XCTUnwrap(TrackNode.node(at: path, in: vm.tracks))
        let queue = try XCTUnwrap(vm.playbackQueue(at: path, requested: current, formatOrder: ["wav", "mp3"]))
        XCTAssertEqual(queue.tracks.map(\.title), ["01.wav", "02.wav"])
        XCTAssertEqual(queue.startIndex, 0)
        XCTAssertEqual(vm.audioTracks.count, 4, "目录登记完整版本，队列仍按明确版本选择")
        XCTAssertNil(TrackNode.node(at: [0, 1], in: vm.tracks)?.duration)
        XCTAssertNil(TrackNode.node(at: [0, 3], in: vm.tracks)?.duration)
        XCTAssertNotNil(queue.tracks[0].pendingSourceTrackRef)
        XCTAssertNotNil(queue.tracks[1].pendingSourceTrackRef)
        let requests = await provider.mediaRequests
        XCTAssertTrue(requests.isEmpty, "点击只校验队列，所有媒体解析由播放器接管")
    }

    func testOfficialTrackPreparationKeepsItsExistingQueueAndRoute() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OfficialQueueURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let api = AsmrAPI(client: APIClient(baseURL: URL(string: "https://official-queue.test")!, session: session))
        let work = try JSONDecoder().decode(Work.self, from: Data(OfficialQueueURLProtocol.workJSON.utf8))
        let vm = WorkDetailViewModel(work: work, api: api)
        await vm.load()
        XCTAssertNil(vm.error, "官方夹具必须通过真实 API 路径完成加载")
        let original = vm.audioTracks
        XCTAssertEqual(original.count, 2)
        let node = try XCTUnwrap(TrackNode.node(at: [1], in: vm.tracks))
        let prepared = await vm.prepareForPlayback(at: [1], node: node)
        XCTAssertTrue(prepared)
        XCTAssertEqual(vm.audioTracks, original)
        let queue = try XCTUnwrap(vm.playbackQueue(at: [1], requested: node,
                                                   formatOrder: TrackSelectionPolicy.defaultAudioFormats))
        XCTAssertEqual(queue.tracks, original)
        XCTAssertEqual(queue.startIndex, 1)
        XCTAssertTrue(queue.tracks.allSatisfy { $0.mediaRoute == .asmrOne })
        XCTAssertNil(vm.error)
    }

    func testQueueKeepsPendingReferencesUntilPlayerInstallsTracks() async throws {
        let (vm, _) = try await makeLoadedViewModel(trackCount: 2)
        let requested = try XCTUnwrap(TrackNode.node(at: [0], in: vm.tracks))
        XCTAssertTrue(vm.audioTracks.allSatisfy { $0.streamUrl == nil && $0.pendingSourceTrackRef != nil })
        let prepared = await vm.prepareForPlayback(at: [0], node: requested)
        XCTAssertTrue(prepared)
        let queue = try XCTUnwrap(vm.playbackQueue(at: [0], requested: requested,
                                                   formatOrder: TrackSelectionPolicy.defaultAudioFormats))
        let track = queue.tracks[0]
        XCTAssertTrue(track.mediaRoute.isExternal, "外源轨道必须走外源路由")
        XCTAssertNil(track.streamUrl, "缺少地址不使用假 URL 占位")
        XCTAssertNotNil(track.pendingSourceTrackRef, "点击轨也由播放器解析，以便停止和换轨统一取消")
        XCTAssertNil(queue.tracks[1].streamUrl)
        XCTAssertNotNil(queue.tracks[1].pendingSourceTrackRef, "下一首保留真实引用，交给播放器按需解析")
        XCTAssertNil(AudioCacheKey(track: track), "外源轨道不得进入 asmr.one 字节缓存")
        XCTAssertNotNil(track.sourceMount, "轨道携带来源身份")
    }

    func testPendingTrackCopiesPreserveIdentityAndResolvedTransport() async throws {
        let (vm, _) = try await makeLoadedViewModel(trackCount: 1, duration: nil)
        let pending = try XCTUnwrap(vm.audioTracks.first)
        let lyric = pending.withLyricUrl("https://lyrics.example.test/one.vtt")
        XCTAssertNil(lyric.streamUrl)
        XCTAssertEqual(lyric.pendingSourceTrackRef, pending.pendingSourceTrackRef)
        let expiry = Date(timeIntervalSince1970: 2_000_000_000)
        let media = ResolvedExternalMedia(
            url: URL(string: "https://media.example.test/master.m3u8")!,
            headers: ["Referer": "https://source.example.test/", "X-Media": "value"],
            userAgent: "source-media-agent", kind: .hls,
            supportsByteRangeCache: true, supportsAudioEffects: true, expiresAt: expiry)
        let resolved = try lyric.resolvingExternalMedia(media)
        XCTAssertEqual(resolved.id, lyric.id)
        XCTAssertEqual(resolved.workId, lyric.workId)
        XCTAssertEqual(resolved.sourceMount, lyric.sourceMount)
        XCTAssertEqual(resolved.hash, lyric.hash)
        XCTAssertEqual(resolved.title, lyric.title)
        XCTAssertEqual(resolved.album, lyric.album)
        XCTAssertEqual(resolved.artist, lyric.artist)
        XCTAssertEqual(resolved.artworkUrl, lyric.artworkUrl)
        XCTAssertEqual(resolved.lyricUrl, lyric.lyricUrl)
        XCTAssertEqual(resolved.duration, lyric.duration)
        XCTAssertNil(resolved.pendingSourceTrackRef)
        XCTAssertEqual(resolved.streamUrl, media.url.absoluteString)
        guard case .external(let route) = resolved.mediaRoute else {
            return XCTFail("解析后的音轨不能变成官方来源")
        }
        XCTAssertEqual(route.headers, media.headers)
        XCTAssertEqual(route.userAgent, media.userAgent)
        XCTAssertEqual(route.kind, .hls)
        XCTAssertEqual(route.expiresAt, expiry)
        XCTAssertFalse(route.supportsByteRangeCache, "解析结果不能扩大原来源能力")
        XCTAssertFalse(route.supportsAudioEffects)
    }

    func testPendingFactoryRejectsMismatchedReferencesAndInvalidURLResults() async throws {
        let (vm, _) = try await makeLoadedViewModel(trackCount: 1)
        let pending = try XCTUnwrap(vm.audioTracks.first)
        let reference = try XCTUnwrap(pending.pendingSourceTrackRef)
        let mount = try XCTUnwrap(pending.sourceMount)
        let work = try XCTUnwrap(vm.work)
        let node = try XCTUnwrap(vm.tracks.first)
        let wrongTrack = SourceTrackRef(work: reference.work, rawTrackKey: "different-track")
        let wrongWork = SourceTrackRef(
            work: SourceWorkRef(descriptor: reference.work.descriptor, rawWorkKey: "different-work"),
            rawTrackKey: reference.rawTrackKey)
        for mismatched in [wrongTrack, wrongWork] {
            XCTAssertNil(AudioTrack.external(from: node, work: work, mount: mount,
                                             capabilities: .readOnlyExternal, workTitle: work.title,
                                             sourceTrackRef: mismatched))
        }
        let media = ResolvedExternalMedia(
            url: URL(string: "http://media.example.test/insecure.mp3")!, headers: [:],
            userAgent: "source-media-agent", kind: .progressiveAudio,
            supportsByteRangeCache: false, supportsAudioEffects: false, expiresAt: nil)
        XCTAssertThrowsError(try pending.resolvingExternalMedia(media)) {
            XCTAssertEqual($0 as? ExternalSourceError, .unsupportedMedia)
        }
        XCTAssertEqual(pending.pendingSourceTrackRef, reference)
        XCTAssertNil(pending.streamUrl)
    }

    // MARK: - 目录元数据

    func testDirectoryProvidedDurationsArePreservedWithoutMediaProbes() async throws {
        let (vm, _) = try await makeLoadedViewModel(trackCount: 2, duration: 272)
        XCTAssertEqual(vm.tracks.count, 2)
        for (index, node) in vm.tracks.enumerated() {
            XCTAssertEqual(node.duration, 272, "第 \(index) 行保留目录提供的时长")
        }
        XCTAssertEqual(vm.audioTracks.first?.duration, 272, "播放轨道与文件树同一份时长")
    }

    func testMissingDirectoryDurationDoesNotGatePlayback() async throws {
        let (vm, _) = try await makeLoadedViewModel(trackCount: 2, duration: nil)
        XCTAssertNil(vm.tracks[0].duration, "读不到时长时留空")
        let requested = try XCTUnwrap(TrackNode.node(at: [0], in: vm.tracks))
        let prepared = await vm.prepareForPlayback(at: [0], node: requested)
        XCTAssertTrue(prepared)
        XCTAssertNotNil(vm.playbackQueue(at: [0], requested: requested,
                                        formatOrder: TrackSelectionPolicy.defaultAudioFormats),
                        "时长缺失不影响播放")
        XCTAssertNil(vm.error)
    }

    func testProvidedDurationsBelowFoldersArePreserved() async throws {
        let provider = try controlledProvider(root: [folder("disc", children: [
            folder("wav", children: [audio("01.wav", duration: 272), audio("02.wav", duration: 272)])
        ])])
        let vm = try makeViewModel(provider: provider)
        await vm.load()
        XCTAssertNil(vm.error)
        XCTAssertNil(vm.tracks[0].duration)
        XCTAssertNil(TrackNode.node(at: [0, 0], in: vm.tracks)?.duration)
        XCTAssertEqual(TrackNode.node(at: [0, 0, 0], in: vm.tracks)?.duration, 272)
        XCTAssertEqual(TrackNode.node(at: [0, 0, 1], in: vm.tracks)?.duration, 272)
        XCTAssertEqual(vm.audioTracks.map(\.duration), [272, 272])
    }

    func testSlowWorkMetadataCannotHideTheTreeOrOverwriteARefresh() async throws {
        let gate = ExternalQueueRequestGate()
        defer { Task { await gate.release() } }
        let provider = try controlledProvider(root: [audio("old.mp3", duration: 111)], workGate: gate)
        let vm = try makeViewModel(provider: provider)
        let oldLoad = Task { @MainActor in await vm.load() }
        try await gate.waitForEntries(1)
        try await waitUntil { vm.tracks.map(\.title) == ["old.mp3"] && !vm.isLoading }
        XCTAssertEqual(vm.audioTracks.map(\.title), ["old.mp3"])
        await provider.replaceRoot([try audio("new.mp3", duration: 222)])
        try await provider.replaceWorkTitle("Refreshed metadata")
        await vm.load(refreshSource: true)
        await gate.release()
        await oldLoad.value
        XCTAssertEqual(vm.tracks.map(\.title), ["new.mp3"])
        XCTAssertEqual(vm.tracks.map(\.duration), [222])
        XCTAssertEqual(vm.audioTracks.map(\.title), ["new.mp3"])
        XCTAssertEqual(vm.audioTracks.map(\.duration), [222])
        XCTAssertEqual(vm.work?.title, "Refreshed metadata")
        XCTAssertFalse(vm.isLoading)
        XCTAssertNil(vm.error)
    }

    func testRefreshRejectsOldNodeAtReusedPathWithoutResolvingMedia() async throws {
        let provider = try controlledProvider(root: [folder("old")], directories: [
            "old": [pendingAudio("old.mp3")], "new": [pendingAudio("new.mp3")]
        ])
        let vm = try makeViewModel(provider: provider)
        await vm.load()
        await vm.fillDirectory(at: [0])
        let oldNode = try XCTUnwrap(TrackNode.node(at: [0, 0], in: vm.tracks))
        await provider.replaceRoot([try folder("new")])
        await vm.load(refreshSource: true)
        await vm.fillDirectory(at: [0])
        let newNode = try XCTUnwrap(TrackNode.node(at: [0, 0], in: vm.tracks))
        let prepared = await vm.prepareForPlayback(at: [0, 0], node: newNode)
        XCTAssertTrue(prepared)
        let stalePrepared = await vm.prepareForPlayback(at: [0, 0], node: oldNode)
        XCTAssertFalse(stalePrepared)
        XCTAssertEqual(vm.audioTracks.map(\.title), ["new.mp3"])
        XCTAssertNil(TrackNode.node(at: [0, 0], in: vm.tracks)?.duration)
        XCTAssertNotNil(vm.audioTracks.first?.pendingSourceTrackRef)
        XCTAssertNil(vm.audioTracks.first?.streamUrl)
        let requests = await provider.mediaRequests
        XCTAssertTrue(requests.isEmpty)
        let current = try XCTUnwrap(TrackNode.node(at: [0, 0], in: vm.tracks))
        let queue = try XCTUnwrap(vm.playbackQueue(at: [0, 0], requested: current,
                                                   formatOrder: TrackSelectionPolicy.defaultAudioFormats))
        XCTAssertEqual(queue.tracks.map(\.title), ["new.mp3"])
    }

    func testLateDirectoryResponseCannotFillTheRefreshedDirectory() async throws {
        let gate = ExternalQueueRequestGate()
        defer { Task { await gate.release() } }
        let provider = try controlledProvider(root: [folder("old")], directories: [
            "old": [audio("old.mp3")], "new": [audio("new.mp3")]
        ], blockedDirectory: "old", directoryGate: gate)
        let vm = try makeViewModel(provider: provider)
        await vm.load()
        let oldExpansion = Task { @MainActor in await vm.fillDirectory(at: [0]) }
        try await gate.waitForEntries(1)
        XCTAssertEqual(vm.directoryLoadState(at: [0]), .loading)
        await provider.replaceRoot([try folder("new")])
        await vm.load(refreshSource: true)
        await vm.fillDirectory(at: [0])
        await gate.release()
        await oldExpansion.value
        XCTAssertEqual(vm.tracks[0].title, "new")
        XCTAssertEqual(vm.tracks[0].children?.map(\.title), ["new.mp3"])
        XCTAssertEqual(vm.directoryLoadState(at: [0]), .loaded)
        XCTAssertNil(vm.error)
    }

    func testExplicitRefreshInvalidatesSourceCacheOnlyWhenRequested() async throws {
        let provider = try controlledProvider(root: [folder("nested")], directories: ["nested": [audio("01.mp3")]])
        let vm = try makeViewModel(provider: provider)
        await vm.load()
        await vm.fillDirectory(at: [0])
        await vm.load()
        let beforeRefresh = await provider.invalidationCount
        XCTAssertEqual(beforeRefresh, 0)
        await vm.load(refreshSource: true)
        let afterRefresh = await provider.invalidationCount
        XCTAssertEqual(afterRefresh, 1)
    }

    func testFirstScreenDoesNotStartAnyPendingMediaRequests() async throws {
        let gate = ExternalQueueRequestGate()
        let provider = try controlledProvider(root: [pendingAudio("01.mp3"), pendingAudio("02.mp3")],
                                               blockedMediaKey: "track/01.mp3", mediaGate: gate)
        let vm = try makeViewModel(provider: provider)
        let loading = Task { @MainActor in await vm.load() }
        do {
            try await waitUntil { vm.tracks.count == 2 && !vm.isLoading }
            XCTAssertEqual(vm.audioTracks.count, 2)
            XCTAssertTrue(vm.audioTracks.allSatisfy { $0.streamUrl == nil && $0.pendingSourceTrackRef != nil })
            XCTAssertTrue(vm.tracks.allSatisfy { $0.duration == nil })
            let requests = await provider.mediaRequests
            XCTAssertTrue(requests.isEmpty)
        } catch {
            await gate.release()
            await loading.value
            throw error
        }
        await gate.release()
        await loading.value
    }

    func testPreparingTappedTrackDoesNotResolveAnyQueueMember() async throws {
        let gate = ExternalQueueRequestGate()
        let provider = try controlledProvider(
            root: [pendingAudio("01.mp3"), pendingAudio("02.mp3"), pendingAudio("03.mp3")],
            blockedMediaKey: "track/01.mp3", mediaGate: gate)
        let vm = try makeViewModel(provider: provider)
        try await finishWithoutReleasing(gate) { await vm.load() }
        let node = try XCTUnwrap(TrackNode.node(at: [0], in: vm.tracks))
        var prepared: Bool?
        let preparing = Task { @MainActor in
            prepared = await vm.prepareForPlayback(at: [0], node: node)
        }
        do {
            try await waitUntil { prepared != nil }
            XCTAssertEqual(prepared, true)
            let queue = try XCTUnwrap(vm.playbackQueue(at: [0], requested: node,
                                                       formatOrder: TrackSelectionPolicy.defaultAudioFormats))
            XCTAssertEqual(queue.tracks.map(\.title), ["01.mp3", "02.mp3", "03.mp3"])
            XCTAssertTrue(queue.tracks.allSatisfy { $0.pendingSourceTrackRef != nil && $0.streamUrl == nil })
            XCTAssertTrue(queue.tracks.allSatisfy { $0.duration == nil })
            let requests = await provider.mediaRequests
            XCTAssertTrue(requests.isEmpty)
        } catch {
            await gate.release()
            await preparing.value
            throw error
        }
        await gate.release()
        await preparing.value
    }

    func testDelayedMetadataFailureRemainsVisibleAfterQueueValidation() async throws {
        let gate = ExternalQueueRequestGate()
        defer { Task { await gate.release() } }
        let missing = try TrackNode(type: .audio, title: "Missing", hash: "missing",
                                    sourceTrackMount: SourceTrackMount(rawTrackKey: "missing"))
        let provider = try controlledProvider(root: [missing], workGate: gate)
        let vm = try makeViewModel(provider: provider)
        let loading = Task { @MainActor in await vm.load() }
        try await gate.waitForEntries(1)
        try await waitUntil { !vm.isLoading && vm.tracks.count == 1 }
        let selected = try XCTUnwrap(vm.tracks.first)
        let prepared = await vm.prepareForPlayback(at: [0], node: selected)
        XCTAssertTrue(prepared, "校验通过只表示真实引用可交给播放器，不宣称媒体解析成功")
        await provider.setWorkFailure(.workNotFound)
        await gate.release()
        await loading.value
        // vm.error 是已按当前语言解析的文案，期望值必须走同一条语言表链路，不能取原始中文键。
        XCTAssertEqual(vm.error, NeiroLocalization.string(ExternalSourceError.workNotFound.localizedDescription))
        let retried = await vm.prepareForPlayback(at: [0], node: selected)
        XCTAssertTrue(retried)
        XCTAssertEqual(vm.error, NeiroLocalization.string(ExternalSourceError.workNotFound.localizedDescription),
                       "队列校验不能清除详情加载错误")
        let requests = await provider.mediaRequests
        XCTAssertTrue(requests.isEmpty)
    }

    func testInvalidProvidedURLDoesNotBecomeAnUnresolvedFallback() async throws {
        let bad = try TrackNode(type: .audio, title: "Bad", hash: "bad",
                                mediaStreamUrl: "file:///private/invalid.mp3",
                                sourceTrackMount: SourceTrackMount(rawTrackKey: "bad"))
        let provider = try controlledProvider(root: [bad, audio("02.mp3")])
        let vm = try makeViewModel(provider: provider)
        await vm.load()
        XCTAssertEqual(vm.tracks.count, 2, "原始文件树保留失败节点供定位")
        XCTAssertEqual(vm.audioTracks.map(\.title), ["02.mp3"])
        let prepared = await vm.prepareForPlayback(at: [0], node: bad)
        XCTAssertFalse(prepared)
        XCTAssertEqual(vm.error, NeiroLocalization.string(ExternalSourceError.unsupportedMedia.localizedDescription))
        let requests = await provider.mediaRequests
        XCTAssertTrue(requests.isEmpty)
    }

    func testDirectoryRetryKeepsErrorsScopedToEachPath() async throws {
        let gate = ExternalQueueRequestGate()
        defer { Task { await gate.release() } }
        let provider = try controlledProvider(root: [folder("first"), folder("second")], directories: [
            "first": [audio("01.mp3")], "second": [audio("02.mp3")]
        ], blockedDirectory: "first", directoryGate: gate)
        let vm = try makeViewModel(provider: provider)
        let firstFailure = ExternalSourceError.remoteApplicationError(code: 500, message: "first directory failed")
        let secondFailure = ExternalSourceError.remoteApplicationError(code: 403, message: "second directory denied")
        await provider.setDirectoryFailure(firstFailure, for: "first")
        await vm.load()
        XCTAssertEqual(vm.directoryLoadState(at: [0]), .idle)
        await vm.fillDirectory(at: [0])
        XCTAssertEqual(vm.directoryLoadState(at: [0]), .failed(firstFailure.localizedDescription))
        XCTAssertNil(vm.error, "目录错误只由该路径的目录状态持有")

        await provider.setDirectoryFailure(nil, for: "first")
        let retry = Task { @MainActor in await vm.fillDirectory(at: [0]) }
        try await gate.waitForEntries(1)
        XCTAssertEqual(vm.directoryLoadState(at: [0]), .loading)
        await provider.setDirectoryFailure(secondFailure, for: "second")
        await vm.fillDirectory(at: [1])
        await gate.release()
        await retry.value
        XCTAssertEqual(vm.tracks[0].children?.map(\.title), ["01.mp3"])
        XCTAssertEqual(vm.directoryLoadState(at: [0]), .loaded)
        XCTAssertEqual(vm.directoryLoadState(at: [1]), .failed(secondFailure.localizedDescription),
                       "第一个目录成功不能清掉第二个目录的失败")
        XCTAssertNil(vm.error)

        await provider.setDirectoryFailure(nil, for: "second")
        await vm.fillDirectory(at: [1])
        XCTAssertEqual(vm.tracks[1].children?.map(\.title), ["02.mp3"])
        XCTAssertEqual(vm.directoryLoadState(at: [1]), .loaded)
        XCTAssertNil(vm.error)
    }

    func testEmptyDirectorySuccessIsLoadedAndNotRequestedAgain() async throws {
        let provider = try controlledProvider(root: [folder("empty")], directories: ["empty": []])
        let vm = try makeViewModel(provider: provider)
        await vm.load()
        XCTAssertEqual(vm.directoryLoadState(at: [0]), .idle)
        await vm.fillDirectory(at: [0])
        XCTAssertEqual(vm.tracks[0].children, [])
        XCTAssertEqual(vm.directoryLoadState(at: [0]), .loaded)
        await vm.fillDirectory(at: [0])
        await vm.fillDirectory(at: [0])
        let requests = await provider.directoryRequests
        XCTAssertEqual(requests, ["empty"])
        XCTAssertNil(vm.error)
    }

    func testLoadingDirectoryDoesNotStartDuplicateRequests() async throws {
        let gate = ExternalQueueRequestGate()
        defer { Task { await gate.release() } }
        let provider = try controlledProvider(root: [folder("nested")],
                                               directories: ["nested": [audio("01.mp3")]],
                                               blockedDirectory: "nested", directoryGate: gate)
        let vm = try makeViewModel(provider: provider)
        await vm.load()
        let expansion = Task { @MainActor in await vm.fillDirectory(at: [0]) }
        try await gate.waitForEntries(1)
        XCTAssertEqual(vm.directoryLoadState(at: [0]), .loading)
        await vm.fillDirectory(at: [0])
        let pendingRequests = await provider.directoryRequests
        XCTAssertEqual(pendingRequests, ["nested"])
        await gate.release()
        await expansion.value
        XCTAssertEqual(vm.directoryLoadState(at: [0]), .loaded)
        XCTAssertEqual(vm.tracks[0].children?.map(\.title), ["01.mp3"])
    }

    func testCancelledDirectoryCanBeRetriedWithoutAStuckLoadingState() async throws {
        let gate = ExternalQueueRequestGate()
        defer { Task { await gate.release() } }
        let provider = try controlledProvider(root: [folder("nested")],
                                               directories: ["nested": [audio("01.mp3")]],
                                               blockedDirectory: "nested", directoryGate: gate)
        let vm = try makeViewModel(provider: provider)
        await vm.load()
        let expansion = Task { @MainActor in await vm.fillDirectory(at: [0]) }
        try await gate.waitForEntries(1)
        expansion.cancel()
        await gate.release()
        await expansion.value
        XCTAssertEqual(vm.directoryLoadState(at: [0]), .idle)
        XCTAssertEqual(vm.tracks[0].children, [])
        await vm.fillDirectory(at: [0])
        XCTAssertEqual(vm.directoryLoadState(at: [0]), .loaded)
        let requests = await provider.directoryRequests
        XCTAssertEqual(requests, ["nested", "nested"])
    }

    // MARK: - 子目录

    func testMixedDirectoryUsesTheFileTreeWithoutLoadingDuplicateChildCards() async throws {
        let provider = try controlledProvider(root: [folder("child"), audio("root.mp3")],
                                               directories: ["child": [audio("child.mp3")]])
        let vm = try makeViewModel(provider: provider)
        await vm.load()
        XCTAssertNil(vm.error)
        XCTAssertEqual(vm.tracks.map(\.title), ["child", "root.mp3"])
        await vm.fillDirectory(at: [0])
        XCTAssertNil(vm.error)
        XCTAssertEqual(vm.tracks[0].children?.map(\.title), ["child.mp3"])
        let requested = try XCTUnwrap(TrackNode.node(at: [0, 0], in: vm.tracks))
        let prepared = await vm.prepareForPlayback(at: [0, 0], node: requested)
        XCTAssertTrue(prepared)
        let current = try XCTUnwrap(TrackNode.node(at: [0, 0], in: vm.tracks))
        let queue = try XCTUnwrap(vm.playbackQueue(at: [0, 0], requested: current,
                                                   formatOrder: TrackSelectionPolicy.defaultAudioFormats))
        XCTAssertEqual(queue.tracks.map(\.title), ["child.mp3"])
        let childRequests = await provider.childWorkRequestCount
        XCTAssertEqual(childRequests, 0, "文件树目录不再请求另一套作品卡片")
    }

    // MARK: - 辅助

    private func audio(_ title: String, duration: Double? = nil) throws -> TrackNode {
        try TrackNode(type: .audio, title: title, hash: "track/\(title)",
                      mediaStreamUrl: "https://media.example.test/\(title)",
                      duration: duration,
                      sourceTrackMount: SourceTrackMount(rawTrackKey: "track/\(title)"))
    }

    private func pendingAudio(_ title: String, duration: Double? = nil) throws -> TrackNode {
        try TrackNode(type: .audio, title: title, hash: "track/\(title)", duration: duration,
                      sourceTrackMount: SourceTrackMount(rawTrackKey: "track/\(title)"))
    }

    private func folder(_ key: String, children: [TrackNode] = []) throws -> TrackNode {
        try TrackNode(type: .folder, title: key, hash: "dir/\(key)", children: children,
                      sourceTrackMount: SourceTrackMount(rawTrackKey: key))
    }

    private func controlledProvider(root: [TrackNode], directories: [String: [TrackNode]] = [:],
                                    blockedDirectory: String? = nil,
                                    directoryGate: ExternalQueueRequestGate? = nil,
                                    blockedMediaKey: String? = nil,
                                    mediaGate: ExternalQueueRequestGate? = nil,
                                    workGate: ExternalQueueRequestGate? = nil) throws -> ControlledQueueProvider {
        let descriptor = ExternalSourceDescriptor(providerID: ExternalSourceID.alistProvider,
                                                  instanceID: ExternalSourceID.alistMoonInstance,
                                                  displayName: "Asmrmoon", badgeName: "Moon",
                                                  baseURL: URL(string: "https://asmrmoon.example.test")!,
                                                  capabilities: .readOnlyExternal)
        return ControlledQueueProvider(descriptor: descriptor, work: try makeWork(descriptor: descriptor),
                                        root: root, directories: directories,
                                        blockedDirectory: blockedDirectory, directoryGate: directoryGate,
                                        blockedMediaKey: blockedMediaKey, mediaGate: mediaGate, workGate: workGate)
    }

    private func makeViewModel(provider: ControlledQueueProvider) throws -> WorkDetailViewModel {
        let settings = ExternalSourcesSettings(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        settings.setEnabled(true)
        let registry = ExternalSourceRegistry(settings: settings)
        registry.register(provider)
        return WorkDetailViewModel(work: try makeWork(descriptor: provider.descriptor), api: AsmrAPI(),
                                   externalSources: registry)
    }

    /// 时长由目录响应提供，不触发任何媒体读取。
    private func makeLoadedViewModel(trackCount: Int,
                                     duration: Double? = 180) async throws -> (WorkDetailViewModel, [AudioTrack]) {
        let descriptor = ExternalSourceDescriptor(
            providerID: ExternalSourceID.alistProvider,
            instanceID: ExternalSourceID.alistMoonInstance,
            displayName: "Asmrmoon",
            badgeName: "Moon",
            baseURL: URL(string: "https://asmrmoon.example.test")!,
            capabilities: .readOnlyExternal)
        let provider = StubDirectoryProvider(descriptor: descriptor,
                                             trackCount: trackCount,
                                             duration: duration,
                                             base: trackURLBase)
        let settings = ExternalSourcesSettings(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        settings.setEnabled(true)
        let registry = ExternalSourceRegistry(settings: settings)
        registry.register(provider)

        let work = try makeWork(descriptor: descriptor)
        let vm = WorkDetailViewModel(work: work, api: AsmrAPI(), externalSources: registry)
        await vm.load()
        XCTAssertNil(vm.error, "外源加载不应报错")
        XCTAssertEqual(vm.tracks.count, trackCount)
        return (vm, vm.audioTracks)
    }

    private func makeWork(descriptor: ExternalSourceDescriptor) throws -> Work {
        try Work(id: 0,
                 title: "黧落大总攻",
                 sourceId: nil,
                 sourceType: nil,
                 sourceUrl: nil,
                 duration: nil,
                 otherLanguageEditions: nil,
                 sourceMount: SourceMountIdentity(
                    providerID: descriptor.providerID,
                    instanceID: descriptor.instanceID,
                    rawWorkKey: workKey,
                    catalogRJ: nil,
                    sourcePageURL: nil,
                    coverURL: nil,
                    displayTitle: "黧落大总攻",
                    sourceBadge: descriptor.badgeName))
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard condition() else {
            XCTFail("文件树未达到预期状态")
            throw QueueFixtureError.requestDidNotArrive
        }
    }

    private func finishWithoutReleasing(_ gate: ExternalQueueRequestGate,
                                         operation: @escaping @MainActor () async -> Void) async throws {
        var completed = false
        let task = Task { @MainActor in
            await operation()
            completed = true
        }
        do {
            try await waitUntil { completed }
        } catch {
            await gate.release()
            await task.value
            throw error
        }
        await task.value
    }
}

// MARK: - 固定 provider

/// 只按参数返回固定结果，不发起任何网络请求。
private struct StubDirectoryProvider: ExternalSourceProvider {
    let descriptor: ExternalSourceDescriptor
    let trackCount: Int
    let duration: Double?
    let base: String

    func search(keyword: String, page: Int, pageSize: Int) async throws -> ExternalSourcePage<Work> {
        ExternalSourcePage(items: [], page: page, pageSize: pageSize, totalCount: 0)
    }

    func browse(page: Int, pageSize: Int) async throws -> ExternalSourcePage<Work> {
        ExternalSourcePage(items: [], page: page, pageSize: pageSize, totalCount: 0)
    }

    func fetchWork(ref: SourceWorkRef) async throws -> Work {
        try makeWork(rawWorkKey: ref.rawWorkKey)
    }

    func fetchTracks(ref: SourceWorkRef) async throws -> [TrackNode] {
        try (0..<trackCount).map { index in
            let trackKey = "\(ref.rawWorkKey)/track:\(index)"
            return try TrackNode(
                type: .audio,
                title: String(format: "%02d.mp3", index + 1),
                hash: trackKey,
                mediaStreamUrl: nil,
                mediaDownloadUrl: nil,
                size: 1_000_000,
                duration: duration,
                children: nil,
                sourceTrackMount: SourceTrackMount(rawTrackKey: trackKey)
            )
        }
    }

    func resolveMedia(track: SourceTrackRef) async throws -> ResolvedExternalMedia {
        let encoded = track.rawTrackKey.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "t"
        guard let url = URL(string: "\(base)/\(encoded).mp3") else {
            throw ExternalSourceError.mediaNotFound
        }
        return ResolvedExternalMedia(url: url,
                                     headers: [:],
                                     userAgent: ExternalSourceRequestFactory.userAgent,
                                     kind: .progressiveAudio,
                                     supportsByteRangeCache: false,
                                     supportsAudioEffects: false,
                                     expiresAt: nil)
    }

    private func makeWork(rawWorkKey: String) throws -> Work {
        try Work(id: 0,
                 title: rawWorkKey.split(separator: "/").last.map(String.init) ?? rawWorkKey,
                 sourceId: nil,
                 sourceType: nil,
                 sourceUrl: nil,
                 duration: nil,
                 otherLanguageEditions: nil,
                 sourceMount: SourceMountIdentity(
                    providerID: descriptor.providerID,
                    instanceID: descriptor.instanceID,
                    rawWorkKey: rawWorkKey,
                    catalogRJ: nil,
                    sourcePageURL: nil,
                    coverURL: nil,
                    displayTitle: nil,
                    sourceBadge: descriptor.badgeName))
    }
}

/// 在真实异步边界暂停，让重复点击与刷新以确定顺序交错。
private actor ExternalQueueRequestGate {
    private var entries = 0
    private var isReleased = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func suspend() async {
        entries += 1
        guard !isReleased else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func waitForEntries(_ expected: Int) async throws {
        for _ in 0..<200 {
            if entries >= expected { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw QueueFixtureError.requestDidNotArrive
    }

    func release() {
        isReleased = true
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }
}

private enum QueueFixtureError: Error {
    case requestDidNotArrive
}

private actor ControlledQueueProvider: ExternalSourceProvider {
    nonisolated let descriptor: ExternalSourceDescriptor
    private var work: Work
    private var root: [TrackNode]
    private let directories: [String: [TrackNode]]
    private var directoryFailures: [String: ExternalSourceError] = [:]
    private let blockedDirectory: String?
    private let directoryGate: ExternalQueueRequestGate?
    private let blockedMediaKey: String?
    private let mediaGate: ExternalQueueRequestGate?
    private let workGate: ExternalQueueRequestGate?
    private var workFailure: ExternalSourceError?
    private(set) var invalidationCount = 0
    private(set) var childWorkRequestCount = 0
    private(set) var directoryRequests: [String] = []
    private(set) var mediaRequests: [SourceTrackRef] = []
    private(set) var workRequestCount = 0

    init(descriptor: ExternalSourceDescriptor, work: Work, root: [TrackNode],
         directories: [String: [TrackNode]], blockedDirectory: String?,
         directoryGate: ExternalQueueRequestGate?, blockedMediaKey: String?,
         mediaGate: ExternalQueueRequestGate?, workGate: ExternalQueueRequestGate?) {
        self.descriptor = descriptor
        self.work = work
        self.root = root
        self.directories = directories
        self.blockedDirectory = blockedDirectory
        self.directoryGate = directoryGate
        self.blockedMediaKey = blockedMediaKey
        self.mediaGate = mediaGate
        self.workGate = workGate
    }

    func replaceRoot(_ nodes: [TrackNode]) { root = nodes }

    func replaceWorkTitle(_ title: String) throws {
        work = try Work(id: work.id, title: title, sourceMount: work.sourceMount)
    }

    func setWorkFailure(_ failure: ExternalSourceError?) { workFailure = failure }

    func setDirectoryFailure(_ failure: ExternalSourceError?, for key: String) {
        directoryFailures[key] = failure
    }

    func invalidateDirectoryCache() async { invalidationCount += 1 }

    func search(keyword: String, page: Int, pageSize: Int) async throws -> ExternalSourcePage<Work> {
        ExternalSourcePage(items: [], page: page, pageSize: pageSize, totalCount: 0)
    }

    func fetchWork(ref: SourceWorkRef) async throws -> Work {
        workRequestCount += 1
        let snapshot = work
        if workRequestCount == 1 { await workGate?.suspend() }
        if let workFailure { throw workFailure }
        return snapshot
    }

    func fetchTracks(ref: SourceWorkRef) async throws -> [TrackNode] { root }

    func fetchChildWorks(ref: SourceWorkRef) async throws -> [Work] {
        childWorkRequestCount += 1
        throw ExternalSourceError.unsupportedMedia
    }

    func fetchTracks(inDirectory rawWorkKey: String, ref: SourceWorkRef) async throws -> [TrackNode] {
        directoryRequests.append(rawWorkKey)
        if let failure = directoryFailures[rawWorkKey] { throw failure }
        guard let nodes = directories[rawWorkKey] else { throw ExternalSourceError.workNotFound }
        if rawWorkKey == blockedDirectory { await directoryGate?.suspend() }
        return nodes
    }

    func resolveMedia(track: SourceTrackRef) async throws -> ResolvedExternalMedia {
        mediaRequests.append(track)
        if track.rawTrackKey == blockedMediaKey { await mediaGate?.suspend() }
        return ResolvedExternalMedia(
            url: URL(string: "https://media.example.test")!.appendingPathComponent(track.rawTrackKey),
            headers: ["X-Source-Test": "resolved"], userAgent: ExternalSourceRequestFactory.userAgent,
            kind: .progressiveAudio, supportsByteRangeCache: false, supportsAudioEffects: false, expiresAt: nil)
    }
}

private final class OfficialQueueURLProtocol: URLProtocol, @unchecked Sendable {
    static let workJSON = #"{"id":42,"title":"Official work"}"#
    private static let tracksJSON = #"[{"type":"audio","title":"01.mp3","hash":"42/1","duration":180},{"type":"audio","title":"02.mp3","hash":"42/2","duration":180}]"#

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "official-queue.test"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let body: String
        switch url.path {
        case "/api/work/42": body = Self.workJSON
        case "/api/tracks/42": body = Self.tracksJSON
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
