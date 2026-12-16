import XCTest
@testable import Neiro

/// 外部来源增强元数据与目录型来源的懒展开契约。
/// 这两条链路都依赖来源真实返回的字段，字段一旦改名会让界面静默失去内容，
/// 因此用固定响应锁住解码与展示所依赖的形状。
@MainActor
final class ExternalSourceMetadataTests: XCTestCase {
    private var temporarySuites: [String] = []

    override func tearDown() async throws {
        for suite in temporarySuites {
            UserDefaults().removePersistentDomain(forName: suite)
        }
        temporarySuites.removeAll()
        try await super.tearDown()
    }

    // MARK: - 站点标签

    func testPostTagsMergeBothTaxonomiesInOrder() throws {
        let json = """
        {"id":162814,"slug":"rj01728828.html","title":{"rendered":"幻聴オナサポ"},
         "_embedded":{"wp:term":[
           [{"taxonomy":"category","name":"Ear Licking"},{"taxonomy":"category","name":"Healing"}],
           [{"taxonomy":"post_tag","name":"お姉さん"},{"taxonomy":"post_tag","name":"耳舐め"}],
           [{"taxonomy":"actors","name":"田中"}],
           []
         ]}}
        """
        let post = try decodePost(json)
        XCTAssertEqual(post.tagNames, ["Ear Licking", "Healing", "お姉さん", "耳舐め"],
                       "分类与标签合并，声优与空组不进入标签")
    }

    func testPostTagsDropDuplicatesAndBlankNames() throws {
        let json = """
        {"id":1,"_embedded":{"wp:term":[
          [{"taxonomy":"post_tag","name":"耳舐め"},{"taxonomy":"category","name":"耳舐め"}],
          [{"taxonomy":"post_tag","name":"   "},{"taxonomy":"post_tag","name":null}],
          [{"name":"缺分类法"}]
        ]}}
        """
        let post = try decodePost(json)
        XCTAssertEqual(post.tagNames, ["耳舐め"], "重复、空白与缺分类法的词条都不展示")
    }

    func testPostWithoutTermsHasNoTags() throws {
        let post = try decodePost(#"{"id":2}"#)
        XCTAssertTrue(post.tagNames.isEmpty)
    }

    /// 缺少 `_embedded` 不应让整篇作品解码失败。
    func testPostWithoutEmbeddedStillDecodes() throws {
        let post = try decodePost(#"{"id":3,"slug":"rj01728828.html","title":{"rendered":"标题"}}"#)
        XCTAssertEqual(post.id, 3)
        XCTAssertNil(post.coverURL)
        XCTAssertTrue(post.tagNames.isEmpty)
    }

    // MARK: - 增强元数据

    func testMetadataReportsContentOnlyWhenFieldPresent() {
        XCTAssertFalse(ExternalWorkMetadata().hasContent, "全空时界面不渲染元数据区域")
        XCTAssertTrue(ExternalWorkMetadata(genres: ["耳舐め"]).hasContent)
        XCTAssertTrue(ExternalWorkMetadata(price: 880).hasContent)
    }

    func testDiscountPriceOnlyWhenLower() {
        let discounted = ExternalWorkMetadata(price: 880, officialPrice: 1100,
                                              isOnSale: true, discountRate: 20)
        XCTAssertEqual(discounted.strikethroughPrice, 1100)
        XCTAssertEqual(discounted.discountRate, 20)

        let notOnSale = ExternalWorkMetadata(price: 880, officialPrice: 1100, isOnSale: false)
        XCTAssertNil(notOnSale.strikethroughPrice, "未打折不显示原价")

        let samePrice = ExternalWorkMetadata(price: 880, officialPrice: 880, isOnSale: true)
        XCTAssertNil(samePrice.strikethroughPrice, "原价不高于现价不显示删除线")
    }

    // MARK: - 目录型来源的懒展开

    func testLazyDirectoryExpansionFillsOnlyThatDirectory() async throws {
        let provider = StubTreeProvider()
        let (vm, root) = try await makeDetailViewModel(provider: provider)

        // 初始只加载一层：目录节点以空 children 表示「尚未展开」。
        XCTAssertEqual(vm.tracks.count, 3, "根层两条音频 + 一个目录")
        let folderIndex = try XCTUnwrap(vm.tracks.firstIndex(where: { $0.isFolder }))
        XCTAssertEqual(vm.tracks[folderIndex].children?.isEmpty, true, "目录以空数组表示未展开")

        await vm.fillDirectory(at: [folderIndex])
        let filled = try XCTUnwrap(vm.tracks[folderIndex].children)
        XCTAssertEqual(filled.count, 2, "展开后只包含该目录一层")
        XCTAssertTrue(filled.allSatisfy { $0.isAudio })
        XCTAssertEqual(root, vm.work?.sourceMount?.rawWorkKey, "根作品身份不变")
    }

    func testFillingUnknownPathLeavesTreeUnchanged() async throws {
        let provider = StubTreeProvider()
        let (vm, _) = try await makeDetailViewModel(provider: provider)
        let before = vm.tracks
        await vm.fillDirectory(at: [99])
        XCTAssertEqual(vm.tracks.count, before.count, "非法路径不改变文件树")
    }

    func testAudioInsideExpandedDirectoryCanBePreparedForPlayback() async throws {
        let provider = StubTreeProvider()
        let (vm, _) = try await makeDetailViewModel(provider: provider)
        let folderIndex = try XCTUnwrap(vm.tracks.firstIndex(where: { $0.isFolder }))
        await vm.fillDirectory(at: [folderIndex])

        let childPath = [folderIndex, 0]
        let node = try XCTUnwrap(TrackNode.node(at: childPath, in: vm.tracks))
        XCTAssertNil(node.duration)
        XCTAssertTrue(vm.audioTracks.contains { $0.hash == node.hash && $0.pendingSourceTrackRef != nil },
                      "懒展开后即登记真实引用，尚未解析媒体")

        let prepared = await vm.prepareForPlayback(at: childPath, node: node)
        XCTAssertTrue(prepared, "点击时只校验真实音轨引用，实际解析交给播放器")
        // 媒体准备不扫描时长，也不改变文件树身份。
        let current = try XCTUnwrap(TrackNode.node(at: childPath, in: vm.tracks))
        XCTAssertEqual(current.id, node.id)
        XCTAssertEqual(current.sourceTrackMount, node.sourceTrackMount)
        XCTAssertNil(current.duration)
        let queue = try XCTUnwrap(vm.playbackQueue(at: childPath, requested: current,
                                                   formatOrder: TrackSelectionPolicy.defaultAudioFormats))
        XCTAssertEqual(queue.tracks.count, 2, "同目录兄弟音频一起进入队列")
        XCTAssertEqual(queue.startIndex, 0)
        XCTAssertTrue(queue.tracks.allSatisfy { $0.duration == nil })
        XCTAssertNotNil(queue.tracks[0].pendingSourceTrackRef)
        XCTAssertNotNil(queue.tracks[1].pendingSourceTrackRef)
    }

    // MARK: - 辅助

    private func decodePost(_ json: String) throws -> HentaiAsmrPost {
        try JSONDecoder().decode(HentaiAsmrPost.self, from: Data(json.utf8))
    }

    private func makeDetailViewModel(provider: StubTreeProvider) async throws -> (WorkDetailViewModel, String) {
        let descriptor = provider.descriptor
        let suite = "ExternalMetadataTreeTests-\(UUID().uuidString)"
        temporarySuites.append(suite)
        let settings = ExternalSourcesSettings(defaults: UserDefaults(suiteName: suite)!)
        settings.setEnabled(true)
        let registry = ExternalSourceRegistry(settings: settings)
        registry.register(provider)

        let rootKey = "作品目录"
        let work = try Work(
            id: 0,
            title: "作品目录",
            sourceId: nil,
            sourceType: nil,
            sourceUrl: nil,
            duration: nil,
            otherLanguageEditions: nil,
            sourceMount: SourceMountIdentity(
                providerID: descriptor.providerID,
                instanceID: descriptor.instanceID,
                rawWorkKey: rootKey,
                catalogRJ: nil,
                sourcePageURL: nil,
                coverURL: nil,
                displayTitle: "作品目录",
                sourceBadge: descriptor.badgeName)
        )
        let vm = WorkDetailViewModel(work: work, api: AsmrAPI(), externalSources: registry)
        await vm.load()
        XCTAssertNil(vm.error)
        return (vm, rootKey)
    }
}

// MARK: - 固定目录树 provider

/// 根层返回两条音频与一个目录；该目录下再返回两条音频，用来验证懒展开。
private struct StubTreeProvider: ExternalSourceProvider {
    let descriptor = ExternalSourceDescriptor(
        providerID: ExternalSourceID.alistProvider,
        instanceID: ExternalSourceID.alistMoonInstance,
        displayName: "Asmrmoon",
        badgeName: "Moon",
        baseURL: URL(string: "https://asmrmoon.example.test")!,
        capabilities: .readOnlyExternal)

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
        try rootNodes()
    }

    func fetchTracks(inDirectory rawWorkKey: String, ref: SourceWorkRef) async throws -> [TrackNode] {
        try [
            makeNode(type: .audio, title: "子目录 01.mp3", key: "\(rawWorkKey)/子目录 01.mp3"),
            makeNode(type: .audio, title: "子目录 02.mp3", key: "\(rawWorkKey)/子目录 02.mp3")
        ]
    }

    func resolveMedia(track: SourceTrackRef) async throws -> ResolvedExternalMedia {
        let encoded = track.rawTrackKey.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "t"
        guard let url = URL(string: "https://mooncdn.example.test/\(encoded).mp3") else {
            throw ExternalSourceError.mediaNotFound
        }
        return ResolvedExternalMedia(url: url, headers: [:],
                                     userAgent: ExternalSourceRequestFactory.userAgent,
                                     kind: .progressiveAudio,
                                     supportsByteRangeCache: false,
                                     supportsAudioEffects: false,
                                     expiresAt: nil)
    }

    private func rootNodes() throws -> [TrackNode] {
        let folderPath = "作品目录/子目录"
        return try [
            makeNode(type: .folder, title: "子目录", key: folderPath, children: []),
            makeNode(type: .audio, title: "01.mp3", key: "作品目录/01.mp3"),
            makeNode(type: .audio, title: "02.mp3", key: "作品目录/02.mp3")
        ]
    }

    private func makeNode(type: TrackNode.NodeType, title: String, key: String,
                          children: [TrackNode]? = nil) throws -> TrackNode {
        try TrackNode(type: type, title: title, hash: key,
                      mediaStreamUrl: nil, mediaDownloadUrl: nil,
                      size: 1_000_000, duration: nil, children: children,
                      sourceTrackMount: SourceTrackMount(rawTrackKey: key))
    }

    private func makeWork(rawWorkKey: String) throws -> Work {
        try Work(id: 0,
                 title: rawWorkKey.split(separator: "/").last.map(String.init) ?? rawWorkKey,
                 sourceId: nil, sourceType: nil, sourceUrl: nil, duration: nil,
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

// MARK: - 富详情外部来源同步骨架与超时回退

@MainActor
extension ExternalSourceMetadataTests {
    func testRichExternalDetailSynchronizesMetadataTracksAndEnrichmentBeforeClearingLoading() async throws {
        let descriptor = ExternalSourceDescriptor(
            providerID: ExternalSourceID.jasmrProvider,
            instanceID: ExternalSourceID.jasmrInstance,
            displayName: "JASMR",
            badgeName: "JASMR",
            baseURL: URL(string: "https://www.jasmr.net")!,
            capabilities: .readOnlyExternal
        )
        let provider = ControlledRichExternalProvider(
            descriptor: descriptor,
            rawWorkKey: "rj01150353",
            fetchedPrice: 660,
            enrichedSize: 12_345,
            enrichedDuration: 321
        )
        let (vm, loadTask) = try makeSynchronizedRichVM(
            provider: provider,
            rawWorkKey: "rj01150353",
            timeoutNanoseconds: 2_000_000_000
        )

        await provider.tracksFinished.wait()
        await provider.workEntered.wait()
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertTrue(vm.isLoading, "富详情外部来源在元数据返回前应继续保持骨架状态")

        provider.workRelease.open()
        await provider.enrichEntered.wait()
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertTrue(vm.isLoading, "富详情外部来源在音轨时长与大小预算内补全完成前应等待再放行")

        provider.enrichRelease.open()
        await loadTask.value

        XCTAssertFalse(vm.isLoading)
        XCTAssertNil(vm.error)
        XCTAssertEqual(vm.work?.externalMetadata?.price, 660)
        XCTAssertEqual(vm.tracks.first?.size, 12_345)
        XCTAssertEqual(vm.tracks.first?.duration, 321)
        XCTAssertEqual(vm.work?.externalMetadata?.totalDurationSeconds, 321)
    }

    func testRichExternalDetailEnrichmentTimeoutUnblocksFirstScreenThenAppliesLateEnrichment() async throws {
        let descriptor = ExternalSourceDescriptor(
            providerID: ExternalSourceID.hentaiAsmrProvider,
            instanceID: ExternalSourceID.hentaiAsmrInstance,
            displayName: "HentaiASMR",
            badgeName: "HentaiASMR",
            baseURL: URL(string: "https://hentaiasmr.moe")!,
            capabilities: .readOnlyExternal
        )
        let provider = ControlledRichExternalProvider(
            descriptor: descriptor,
            rawWorkKey: "post:42",
            fetchedPrice: 1155,
            enrichedSize: 54_321,
            enrichedDuration: 180
        )
        provider.workRelease.open()
        let (vm, loadTask) = try makeSynchronizedRichVM(
            provider: provider,
            rawWorkKey: "post:42",
            timeoutNanoseconds: 40_000_000
        )

        await provider.enrichEntered.wait()
        await loadTask.value

        XCTAssertFalse(vm.isLoading, "超过同步补全预算后应先放行首屏")
        XCTAssertNil(vm.error)
        XCTAssertEqual(vm.work?.externalMetadata?.price, 1155)
        XCTAssertNil(vm.tracks.first?.duration)

        provider.enrichRelease.open()
        for _ in 0..<50 where vm.tracks.first?.duration == nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertEqual(vm.tracks.first?.size, 54_321)
        XCTAssertEqual(vm.tracks.first?.duration, 180)
        XCTAssertEqual(vm.work?.externalMetadata?.totalDurationSeconds, 180)
    }

    func testEstimatedTitleLineCountAdaptsOneTwoAndThreeLines() {
        XCTAssertEqual(RichExternalMetadataSkeleton.estimatedTitleLineCount(for: "   "), 2)
        XCTAssertEqual(RichExternalMetadataSkeleton.estimatedTitleLineCount(for: "耳舐め特化作品"), 1)
        XCTAssertEqual(
            RichExternalMetadataSkeleton.estimatedTitleLineCount(for: "Short English Audio Track"),
            1
        )
        XCTAssertEqual(
            RichExternalMetadataSkeleton.estimatedTitleLineCount(for: "添い寝で勃起するとかサイテー♪【ソフトマゾ向け】"),
            2
        )
        XCTAssertEqual(
            RichExternalMetadataSkeleton.estimatedTitleLineCount(
                for: "【実演・バイノーラル収録】静かな夜に二人きりで囁かれながら過ごすとろける癒やし時間たっぷり収録版"
            ),
            3
        )
    }

    private func makeSynchronizedRichVM(
        provider: ControlledRichExternalProvider,
        rawWorkKey: String,
        timeoutNanoseconds: UInt64
    ) throws -> (WorkDetailViewModel, Task<Void, Never>) {
        let suite = "ExternalMetadataRichTests-\(UUID().uuidString)"
        temporarySuites.append(suite)
        let settings = ExternalSourcesSettings(defaults: UserDefaults(suiteName: suite)!)
        settings.setEnabled(true)
        let registry = ExternalSourceRegistry(settings: settings)
        registry.register(provider)

        let mount = SourceMountIdentity(
            providerID: provider.descriptor.providerID,
            instanceID: provider.descriptor.instanceID,
            rawWorkKey: rawWorkKey,
            catalogRJ: "RJ01150353",
            sourcePageURL: provider.descriptor.baseURL,
            coverURL: nil,
            displayTitle: "同步测试作品",
            sourceBadge: provider.descriptor.badgeName
        )
        let initialWork = try Work(
            id: 0,
            title: "同步测试作品",
            sourceId: "RJ01150353",
            sourceType: nil,
            sourceUrl: nil,
            duration: nil,
            otherLanguageEditions: nil,
            sourceMount: mount
        )
        let vm = WorkDetailViewModel(
            work: initialWork,
            api: AsmrAPI(),
            externalSources: registry,
            richEnrichmentTimeoutNanoseconds: timeoutNanoseconds
        )
        let task = Task { @MainActor in
            await vm.load()
        }
        return (vm, task)
    }
}

private final class RichTestGate: @unchecked Sendable {
    private let lock = NSLock()
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        let isOpened = lock.withLock { opened }
        guard !isOpened else { return }
        await withCheckedContinuation { continuation in
            lock.lock()
            if opened {
                lock.unlock()
                continuation.resume()
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }

    func open() {
        let pending = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            opened = true
            let list = waiters
            waiters.removeAll()
            return list
        }
        pending.forEach { $0.resume() }
    }
}

private final class ControlledRichExternalProvider: ExternalSourceProvider, @unchecked Sendable {
    let descriptor: ExternalSourceDescriptor
    let rawWorkKey: String
    let fetchedPrice: Int
    let enrichedSize: Int
    let enrichedDuration: Double

    let tracksFinished = RichTestGate()
    let workEntered = RichTestGate()
    let workRelease = RichTestGate()
    let enrichEntered = RichTestGate()
    let enrichRelease = RichTestGate()

    init(descriptor: ExternalSourceDescriptor,
         rawWorkKey: String,
         fetchedPrice: Int,
         enrichedSize: Int,
         enrichedDuration: Double) {
        self.descriptor = descriptor
        self.rawWorkKey = rawWorkKey
        self.fetchedPrice = fetchedPrice
        self.enrichedSize = enrichedSize
        self.enrichedDuration = enrichedDuration
    }

    func search(keyword: String, page: Int, pageSize: Int) async throws -> ExternalSourcePage<Work> {
        ExternalSourcePage(items: [], page: page, pageSize: pageSize, totalCount: 0)
    }

    func browse(page: Int, pageSize: Int) async throws -> ExternalSourcePage<Work> {
        ExternalSourcePage(items: [], page: page, pageSize: pageSize, totalCount: 0)
    }

    func fetchWork(ref: SourceWorkRef) async throws -> Work {
        workEntered.open()
        await workRelease.wait()
        var work = try Work(
            id: 0,
            title: "完整标题",
            sourceId: "RJ01150353",
            sourceType: nil,
            sourceUrl: nil,
            duration: nil,
            otherLanguageEditions: nil,
            circleName: "テスト社団",
            sourceMount: SourceMountIdentity(
                providerID: descriptor.providerID,
                instanceID: descriptor.instanceID,
                rawWorkKey: rawWorkKey,
                catalogRJ: "RJ01150353",
                sourcePageURL: descriptor.baseURL,
                coverURL: nil,
                displayTitle: "完整标题",
                sourceBadge: descriptor.badgeName
            )
        )
        work.externalMetadata = ExternalWorkMetadata(
            price: fetchedPrice,
            rating: 4.8,
            ratingCount: 120,
            salesCount: 300,
            genres: ["耳舐め"]
        )
        return work
    }

    func fetchTracks(ref: SourceWorkRef) async throws -> [TrackNode] {
        defer { tracksFinished.open() }
        return [
            try TrackNode(
                type: .audio,
                title: "主音轨",
                hash: "rich-t1",
                mediaStreamUrl: "https://media.invalid/main.mp3",
                size: nil,
                duration: nil,
                sourceTrackMount: SourceTrackMount(rawTrackKey: "rich-t1"),
                formatHint: "MP3"
            )
        ]
    }

    func enrichTracks(_ tracks: [TrackNode], ref: SourceWorkRef) async -> [TrackNode] {
        enrichEntered.open()
        await enrichRelease.wait()
        return tracks.compactMap { node in
            try? TrackNode(
                type: node.type,
                title: node.title,
                hash: node.hash,
                mediaStreamUrl: node.mediaStreamUrl,
                size: enrichedSize,
                duration: enrichedDuration,
                children: node.children,
                sourceTrackMount: node.sourceTrackMount,
                formatHint: node.formatHint
            )
        }
    }

    func resolveMedia(track: SourceTrackRef) async throws -> ResolvedExternalMedia {
        ResolvedExternalMedia(
            url: URL(string: "https://media.invalid/main.mp3")!,
            headers: [:],
            userAgent: ExternalSourceRequestFactory.userAgent,
            kind: .progressiveAudio,
            supportsByteRangeCache: false,
            supportsAudioEffects: false,
            expiresAt: nil
        )
    }
}
