import XCTest
@testable import Neiro

/// 外源音轨工厂契约：节点到播放轨道的字段映射与媒体路由透传。
/// 路由决定播放链路（原生资产 vs asmr.one 字节缓存），因此与缓存身份一起锁定。
final class ExternalAudioTrackFactoryTests: XCTestCase {

    private let trackKey = "asmr1/RJ01728828/track:0"
    private let workTitle = "晚晚 老婆系列"
    private let lyricURL = "https://example.invalid/x.vtt"

    private func makeMount(rawWorkKey: String = "asmr1/RJ01728828",
                           catalogRJ: String? = "RJ01728828",
                           displayTitle: String? = "晚晚 老婆系列") -> SourceMountIdentity {
        SourceMountIdentity(
            providerID: ExternalSourceID.alistProvider,
            instanceID: ExternalSourceID.alistMoonInstance,
            rawWorkKey: rawWorkKey,
            catalogRJ: catalogRJ,
            sourcePageURL: URL(string: "https://asmrmoon.com/work")!,
            coverURL: URL(string: "https://cover.invalid/RJ01728828.jpg")!,
            displayTitle: displayTitle)
    }

    private func makeWork(id: Int = 1_000_000_001, mount: SourceMountIdentity?) throws -> Work {
        try Work(id: id,
                 title: workTitle,
                 sourceId: mount?.catalogRJ,
                 sourceType: "dlsite",
                 sourceUrl: "https://asmrmoon.com/work",
                 duration: 600,
                 otherLanguageEditions: nil,
                 sourceMount: mount)
    }

    private func makeNode(type: TrackNode.NodeType? = .audio,
                          title: String = "01.mp3",
                          rawTrackKey: String? = nil,
                          mediaStreamUrl: String? = "https://media.invalid/audio/01.mp3",
                          duration: Double? = 120,
                          includeTrackMount: Bool = true) throws -> TrackNode {
        let key = rawTrackKey ?? trackKey
        return try TrackNode(type: type,
                             title: title,
                             hash: key,
                             mediaStreamUrl: mediaStreamUrl,
                             duration: duration,
                             sourceTrackMount: includeTrackMount ? SourceTrackMount(rawTrackKey: key) : nil)
    }

    private func makeTrack(node: TrackNode,
                           mount: SourceMountIdentity,
                           work: Work,
                           capabilities: SourceCapabilities = .readOnlyExternal,
                           sourceTrackRef: SourceTrackRef? = nil) -> AudioTrack? {
        AudioTrack.external(from: node,
                            work: work,
                            mount: mount,
                            capabilities: capabilities,
                            workTitle: workTitle,
                            sourceTrackRef: sourceTrackRef)
    }

    private func makeReference(mount: SourceMountIdentity,
                               capabilities: SourceCapabilities = .readOnlyExternal) throws -> SourceTrackRef {
        let descriptor = ExternalSourceDescriptor(
            providerID: mount.providerID, instanceID: mount.instanceID,
            displayName: "Test source", badgeName: "Test",
            baseURL: try XCTUnwrap(URL(string: "https://asmrmoon.com")), capabilities: capabilities)
        return SourceTrackRef(work: SourceWorkRef(descriptor: descriptor, rawWorkKey: mount.rawWorkKey),
                              rawTrackKey: trackKey)
    }

    // MARK: - 字段映射

    func testExternalTrackCarriesMountIdentityAndArtwork() throws {
        let mount = makeMount()
        let work = try makeWork(mount: mount)
        let node = try makeNode()

        let track = try XCTUnwrap(makeTrack(node: node, mount: mount, work: work), "有效音频节点应产出音轨")
        XCTAssertEqual(track.id, "\(mount.identityKey)|track|\(trackKey)", "id 由挂载身份与轨道键组成")
        XCTAssertEqual(track.hash, trackKey, "hash 为稳定轨道键")
        XCTAssertEqual(track.workId, work.id, "workId 取本地作品 ID")
        XCTAssertEqual(track.sourceId, mount.catalogRJ, "sourceId 取挂载番号")
        XCTAssertEqual(track.artworkUrl, mount.coverURL?.absoluteString, "封面来自挂载")
        XCTAssertEqual(track.sourceMount, mount, "来源身份随轨道透传")
        XCTAssertEqual(track.title, node.title, "标题沿用节点")
        XCTAssertEqual(track.streamUrl, node.mediaStreamUrl, "流地址沿用站点地址，不经镜像拼接")
        XCTAssertEqual(track.album, workTitle, "作品标题映射为专辑")
        XCTAssertEqual(track.duration, node.duration, "时长沿用节点")
        XCTAssertNil(track.artist, "未传社团时 artist 为空")
        XCTAssertNil(track.lyricUrl, "工厂不臆造字幕地址")
    }

    /// 外源媒体不进 asmr.one 的镜像改写与字节缓存链路，路由是唯一的判据。
    func testExternalTrackRoutesToExternalWithoutCacheKey() throws {
        let mount = makeMount()
        let work = try makeWork(mount: mount)
        let node = try makeNode()
        let track = try XCTUnwrap(makeTrack(node: node, mount: mount, work: work))

        guard case .external = track.mediaRoute else {
            return XCTFail("外源音轨必须走 .external 路由，实际：\(track.mediaRoute)")
        }
        XCTAssertTrue(track.mediaRoute.isExternal, "路由标记为外源")
        XCTAssertNotEqual(track.mediaRoute, .asmrOne, "不得落到 asmr.one 链路")
        XCTAssertNil(AudioCacheKey(track: track), "外源音轨不产生 asmr.one 缓存身份")
    }

    func testWithLyricUrlPreservesExternalOriginAndOtherFields() throws {
        let mount = makeMount()
        let work = try makeWork(mount: mount)
        let node = try makeNode()
        let track = try XCTUnwrap(makeTrack(node: node, mount: mount, work: work))

        let updated = track.withLyricUrl(lyricURL)
        XCTAssertEqual(updated.lyricUrl, lyricURL, "字幕地址被替换")
        XCTAssertNil(track.lyricUrl, "原轨道不带字幕")
        XCTAssertNotEqual(updated, track, "仅字幕地址不同的副本")

        guard case .external = updated.mediaRoute else {
            return XCTFail("副本必须保留 .external 路由，实际：\(updated.mediaRoute)")
        }
        XCTAssertEqual(updated.mediaRoute, track.mediaRoute, "媒体路由不变")
        XCTAssertEqual(updated.sourceMount, mount, "来源身份不变")
        XCTAssertEqual(updated.hash, track.hash, "hash 不变")
        XCTAssertNil(AudioCacheKey(track: updated), "副本仍不进 asmr.one 字节缓存")
        XCTAssertEqual(updated.id, track.id, "id 不变")
        XCTAssertEqual(updated.streamUrl, track.streamUrl, "流地址不变")
        XCTAssertEqual(updated.workId, track.workId, "workId 不变")
        XCTAssertEqual(updated.sourceId, track.sourceId, "番号不变")
        XCTAssertEqual(updated.artworkUrl, track.artworkUrl, "封面不变")
        XCTAssertEqual(updated.title, track.title, "标题不变")
    }

    func testResolvedAndLyricCopiesKeepTheReferenceNeededForAnotherResolution() throws {
        let mount = makeMount()
        let work = try makeWork(mount: mount)
        let reference = try makeReference(mount: mount)
        let track = try XCTUnwrap(makeTrack(node: try makeNode(mediaStreamUrl: nil),
                                            mount: mount, work: work, sourceTrackRef: reference))
        let firstMedia = ResolvedExternalMedia(
            url: try XCTUnwrap(URL(string: "https://media.invalid/first.mp3")),
            headers: ["X-Media": "first"], userAgent: "Source/first", kind: .progressiveAudio,
            supportsByteRangeCache: false, supportsAudioEffects: false, expiresAt: nil)
        let resolved = try track.resolvingExternalMedia(firstMedia).withLyricUrl(lyricURL)
        XCTAssertNil(resolved.pendingSourceTrackRef)
        XCTAssertEqual(resolved.sourceTrackRef, reference)
        let secondMedia = ResolvedExternalMedia(
            url: try XCTUnwrap(URL(string: "https://media.invalid/second.m3u8")),
            headers: ["X-Media": "second"], userAgent: "Source/second", kind: .hls,
            supportsByteRangeCache: false, supportsAudioEffects: false,
            expiresAt: Date(timeIntervalSince1970: 2_000_000_000))
        let refreshed = try resolved.resolvingExternalMedia(secondMedia)
        XCTAssertEqual(refreshed.id, track.id)
        XCTAssertEqual(refreshed.sourceTrackRef, reference)
        XCTAssertNil(refreshed.pendingSourceTrackRef)
        XCTAssertEqual(refreshed.lyricUrl, lyricURL)
        XCTAssertEqual(refreshed.streamUrl, secondMedia.url.absoluteString)
        XCTAssertEqual(refreshed.mediaRoute.headers, secondMedia.headers)
        XCTAssertEqual(refreshed.mediaRoute.userAgent, secondMedia.userAgent)
    }

    func testOfficialConstructionAndLyricCopiesKeepTheirExistingRoute() throws {
        let node = try TrackNode(type: .audio, title: "Official", hash: "group/track", duration: 90)
        let track = try XCTUnwrap(AudioTrack(from: node, workId: 123,
                                             baseURL: try XCTUnwrap(URL(string: "https://api.asmr.one")),
                                             artworkUrl: nil))
        let copy = track.withLyricUrl(lyricURL)
        XCTAssertEqual(copy.mediaRoute, .asmrOne)
        XCTAssertEqual(copy.streamUrl, "https://api.asmr.one/api/media/stream/group/track")
        XCTAssertNil(copy.sourceTrackRef)
        XCTAssertNil(copy.pendingSourceTrackRef)
        XCTAssertNotNil(AudioCacheKey(track: copy))
        XCTAssertFalse(copy.needsExternalMediaResolution(at: .distantFuture, startingPlayback: true))
    }

    // MARK: - 拒绝条件

    func testSignedFactoryRequiresAStableMatchingReferenceEvenWhenTheURLIsKnown() throws {
        let mount = makeMount()
        let work = try makeWork(mount: mount)
        let node = try makeNode()
        var capabilities = SourceCapabilities.readOnlyExternal
        capabilities.requiresPerPlaybackMediaResolution = true
        XCTAssertNil(makeTrack(node: node, mount: mount, work: work, capabilities: capabilities))
        let reference = try makeReference(mount: mount, capabilities: capabilities)
        let track = try XCTUnwrap(makeTrack(node: node, mount: mount, work: work,
                                            capabilities: capabilities, sourceTrackRef: reference))
        XCTAssertEqual(track.sourceTrackRef, reference)
        XCTAssertNil(track.pendingSourceTrackRef)
        let wrongTrack = SourceTrackRef(work: reference.work, rawTrackKey: "another-track")
        let wrongWork = SourceTrackRef(
            work: SourceWorkRef(descriptor: reference.work.descriptor, rawWorkKey: "another-work"),
            rawTrackKey: reference.rawTrackKey)
        for mismatched in [wrongTrack, wrongWork] {
            XCTAssertNil(makeTrack(node: node, mount: mount, work: work,
                                   capabilities: capabilities, sourceTrackRef: mismatched))
        }
    }

    func testAudioResolutionRejectsAttachmentKindsAndInvalidHTTPSURLs() throws {
        let mount = makeMount()
        let work = try makeWork(mount: mount)
        let reference = try makeReference(mount: mount)
        let pending = try XCTUnwrap(makeTrack(node: try makeNode(mediaStreamUrl: nil),
                                              mount: mount, work: work, sourceTrackRef: reference))
        let invalidMedia: [(String, ExternalMediaKind)] = [
            ("https://media.invalid/attachment.txt", .file),
            ("https://media.invalid/movie.mp4", .progressiveVideo),
            ("http://media.invalid/audio.mp3", .progressiveAudio),
            ("https:/audio.mp3", .progressiveAudio)
        ]
        for (url, kind) in invalidMedia {
            let media = ResolvedExternalMedia(
                url: try XCTUnwrap(URL(string: url)), headers: [:], userAgent: "Source/test", kind: kind,
                supportsByteRangeCache: false, supportsAudioEffects: false, expiresAt: nil)
            XCTAssertThrowsError(try pending.resolvingExternalMedia(media)) {
                XCTAssertEqual($0 as? ExternalSourceError, .unsupportedMedia)
            }
        }
        XCTAssertEqual(pending.pendingSourceTrackRef, reference)
    }

    func testExternalFactoryRejectsNonAudioNode() throws {
        let mount = makeMount()
        let work = try makeWork(mount: mount)
        let folder = try makeNode(type: .folder, title: "目录")
        let video = try makeNode(type: .video, title: "01.mp4")
        XCTAssertNil(makeTrack(node: folder, mount: mount, work: work), "目录节点不产出音轨")
        XCTAssertNil(makeTrack(node: video, mount: mount, work: work), "视频节点不产出音轨")
    }

    func testExternalFactoryRejectsNodeWithoutStreamURL() throws {
        let mount = makeMount()
        let work = try makeWork(mount: mount)
        let node = try makeNode(mediaStreamUrl: nil)
        XCTAssertNil(makeTrack(node: node, mount: mount, work: work), "无媒体地址不产出音轨")
    }

    func testExternalFactoryRejectsPlaintextHTTPStream() throws {
        let mount = makeMount()
        let work = try makeWork(mount: mount)
        let plaintext = try makeNode(mediaStreamUrl: "http://media.invalid/audio/01.mp3")
        let relative = try makeNode(mediaStreamUrl: "/audio/01.mp3")
        XCTAssertNil(makeTrack(node: plaintext, mount: mount, work: work), "明文 http 地址被拒绝")
        XCTAssertNil(makeTrack(node: relative, mount: mount, work: work), "无 scheme 的地址被拒绝")
    }

    func testExternalFactoryRejectsNodeWithoutTrackMount() throws {
        let mount = makeMount()
        let work = try makeWork(mount: mount)
        let node = try makeNode(includeTrackMount: false)
        XCTAssertNil(node.sourceTrackMount, "节点确实缺少轨道身份")
        XCTAssertNil(makeTrack(node: node, mount: mount, work: work), "缺轨道身份不产出音轨")
    }

    // MARK: - 能力映射

    /// 缓存身份由来源能力决定；只读外源关掉能力后即断开，改成支持则重新接通。
    func testExternalTrackCapabilityMappingDrivesCacheGuard() throws {
        let mount = makeMount()
        let work = try makeWork(mount: mount)
        let node = try makeNode()

        let readOnly = try XCTUnwrap(makeTrack(node: node, mount: mount, work: work,
                                               capabilities: .readOnlyExternal))
        XCTAssertFalse(readOnly.mediaRoute.supportsByteRangeCache, "只读外源声明不支持区间缓存")
        XCTAssertFalse(readOnly.mediaRoute.supportsAudioEffects, "只读外源声明不支持音效")
        XCTAssertNil(AudioCacheKey(track: readOnly), "不支持区间缓存 → 无缓存身份")

        var cachingCapabilities = SourceCapabilities.readOnlyExternal
        cachingCapabilities.supportsByteRangeCache = true
        let caching = try XCTUnwrap(makeTrack(node: node, mount: mount, work: work,
                                              capabilities: cachingCapabilities))
        XCTAssertTrue(caching.mediaRoute.supportsByteRangeCache, "能力声明被映射到路由")
        let key = AudioCacheKey(track: caching)
        XCTAssertNotNil(key, "能力允许时缓存身份由能力而非硬编码决定")
        XCTAssertEqual(key?.workId, work.id, "缓存身份取本地作品 ID")
        XCTAssertEqual(key?.hash, trackKey, "缓存身份取轨道键")
    }
}
