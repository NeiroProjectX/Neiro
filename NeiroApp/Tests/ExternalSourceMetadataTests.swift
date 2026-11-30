import XCTest
@testable import Neiro

/// 外部来源增强元数据与目录型来源的懒展开契约。
/// 这两条链路都依赖来源真实返回的字段，字段一旦改名会让界面静默失去内容，
/// 因此用固定响应锁住解码与展示所依赖的形状。
@MainActor
final class ExternalSourceMetadataTests: XCTestCase {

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
        let settings = ExternalSourcesSettings(defaults: UserDefaults(suiteName: UUID().uuidString)!)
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
