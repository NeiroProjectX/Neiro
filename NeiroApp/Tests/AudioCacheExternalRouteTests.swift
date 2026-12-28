import UniformTypeIdentifiers
import XCTest
@testable import Neiro

/// 缓存身份守卫契约：外源媒体不得进入 asmr.one 的字节缓存与镜像改写链路。
/// 两层守卫分别是路由的能力位（`AudioCacheKey`）与端点主机白名单（`AudioPlaybackRouting`）。
final class AudioCacheExternalRouteTests: XCTestCase {

    private let externalCDNURL = URL(string: "https://cdn.hentaiasmr.moe/mf/1/1.mp3")!
    private let externalTrackKey = "asmr1/RJ01728828/track:0"

    private func makeCacheKey() -> AudioCacheKey {
        AudioCacheKey(workId: 1, hash: "1614939/1895968")!
    }

    private func makeExternalRoute(supportsByteRangeCache: Bool = false,
                                   supportsAudioEffects: Bool = false,
                                   requiresPerPlaybackResolution: Bool = false) -> AudioMediaRoute {
        .external(ExternalMediaRoute(
            headers: [:],
            userAgent: "Neiro/Test",
            supportsByteRangeCache: supportsByteRangeCache,
            supportsAudioEffects: supportsAudioEffects,
            requiresPerPlaybackResolution: requiresPerPlaybackResolution))
    }

    private func makeTrack(route: AudioMediaRoute,
                           workId: Int? = 7,
                           hash: String? = nil) -> AudioTrack {
        AudioTrack(id: "1-1614939/1895968",
                   title: "01.mp3",
                   streamUrl: "https://cdn.hentaiasmr.moe/mf/1/1.mp3",
                   workId: workId,
                   hash: hash ?? externalTrackKey,
                   mediaRoute: route)
    }

    // MARK: - 缓存身份

    func testExternalTrackWithoutByteRangeCapabilityHasNoCacheKey() {
        let track = makeTrack(route: makeExternalRoute())
        XCTAssertTrue(track.mediaRoute.isExternal, "轨道走外源路由")
        XCTAssertEqual(track.workId, 7, "workId 为正")
        XCTAssertEqual(track.hash, externalTrackKey, "hash 非空")
        XCTAssertNil(AudioCacheKey(track: track), "外源媒体不产生 asmr.one 缓存身份")
    }

    /// 守卫只认能力位：能力一旦声明支持区间缓存，缓存身份会照常建立。
    func testExternalCacheKeyIsDrivenByCapabilityFlagOnly() {
        let claiming = makeTrack(route: makeExternalRoute(supportsByteRangeCache: true))
        XCTAssertTrue(claiming.mediaRoute.isExternal, "仍是外源路由")
        XCTAssertNotNil(AudioCacheKey(track: claiming),
                        "外源身份本身不拦截缓存，拦截由来源能力位承担")
    }

    func testAsmrOneTrackKeepsCacheKey() {
        let track = makeTrack(route: .asmrOne)
        let key = AudioCacheKey(track: track)
        XCTAssertNotNil(key, "asmr.one 音轨缓存身份不变（回归）")
        XCTAssertEqual(key?.workId, 7, "workId 进入缓存身份")
        XCTAssertEqual(key?.hash, externalTrackKey, "hash 进入缓存身份")
        XCTAssertNil(AudioCacheKey(track: makeTrack(route: .asmrOne, workId: nil)), "缺 workId → nil（回归）")
        XCTAssertNil(AudioCacheKey(track: makeTrack(route: .asmrOne, workId: 0)), "workId=0 → nil（回归）")
        XCTAssertNil(AudioCacheKey(track: makeTrack(route: .asmrOne, hash: "")), "hash 空串 → nil（回归）")
    }

    // MARK: - 路由守卫

    func testRouteKeepsExternalCDNHostNative() {
        XCTAssertFalse(EndpointID.allEndpoints.contains { $0.host == "cdn.hentaiasmr.moe" },
                       "外部 CDN 不在 asmr.one 端点白名单内")
        XCTAssertEqual(AudioPlaybackRouting.route(forStreamURL: externalCDNURL,
                                                  cacheKey: makeCacheKey(),
                                                  cachingEnabled: true),
                       .native,
                       "即使有缓存身份与开启缓存，外部主机也不进自定义加载器")
    }

    func testRouteUsesCustomLoaderForAsmrOneEndpointHosts() {
        for base in ["https://api.asmr.one", "https://api.asmr-100.com",
                     "https://api.asmr-200.com", "https://api.asmr-300.com"] {
            guard let url = URL(string: "\(base)/api/media/stream/1/2") else {
                return XCTFail("测试地址非法：\(base)")
            }
            XCTAssertEqual(AudioPlaybackRouting.route(forStreamURL: url,
                                                      cacheKey: makeCacheKey(),
                                                      cachingEnabled: true),
                           .customLoader,
                           "\(base) 属于 asmr.one 端点，走自定义加载器")
        }
    }

    func testRouteStaysNativeWhenCachingDisabledOrKeyMissing() {
        guard let url = URL(string: "https://api.asmr.one/api/media/stream/1/2") else {
            return XCTFail("测试地址非法")
        }
        XCTAssertEqual(AudioPlaybackRouting.route(forStreamURL: url, cacheKey: makeCacheKey(), cachingEnabled: false),
                       .native, "缓存总开关关闭 → 原生播放")
        XCTAssertEqual(AudioPlaybackRouting.route(forStreamURL: url, cacheKey: nil, cachingEnabled: true),
                       .native, "无缓存身份 → 原生播放")
    }

    func testRouteStaysNativeOutsideHTTPFamily() {
        XCTAssertEqual(AudioPlaybackRouting.route(forStreamURL: URL(string: "file:///x"),
                                                  cacheKey: makeCacheKey(),
                                                  cachingEnabled: true),
                       .native, "非 http(s) scheme → 原生播放")
        XCTAssertEqual(AudioPlaybackRouting.route(forStreamURL: nil,
                                                  cacheKey: makeCacheKey(),
                                                  cachingEnabled: true),
                       .native, "无地址 → 原生播放")
    }

    func testSelfHostedAudioTrackBuildsScopedCacheKeyAndRoutesToCustomLoader() throws {
        let tgURL = URL(string: "https://tg.example.com/api/media/stream/581/0")!
        let tgTrack = AudioTrack(
            id: "0-tg-581-0",
            title: "深夜录播.mp3",
            streamUrl: tgURL.absoluteString,
            workId: nil,
            hash: "tg/581/0",
            mediaRoute: .selfHosted(headers: ["Authorization": "Bearer secret"])
        )
        let tgKey = try XCTUnwrap(AudioCacheKey(track: tgTrack))
        XCTAssertEqual(tgKey.workId, 0)
        XCTAssertEqual(tgKey.scope, "selfhosted:https://tg.example.com:443")
        XCTAssertEqual(AudioPlaybackRouting.route(
            forStreamURL: tgURL,
            cacheKey: tgKey,
            cachingEnabled: true,
            mediaRoute: tgTrack.mediaRoute
        ), .customLoader)

        // 同 workId/hash 在主站与不同自建服间必须拥有不同 stableIdentifier，防止磁盘分片碰撞。
        let mainKey = try XCTUnwrap(AudioCacheKey(workId: 1, hash: "1/2"))
        let serverATrack = AudioTrack(
            id: "1-1/2",
            title: "track.mp3",
            streamUrl: "https://nas-a.example.com:8888/api/media/stream/1/2",
            workId: 1,
            hash: "1/2",
            mediaRoute: .selfHosted(headers: [:])
        )
        let serverBTrack = AudioTrack(
            id: "1-1/2",
            title: "track.mp3",
            streamUrl: "https://nas-b.example.com:8888/api/media/stream/1/2",
            workId: 1,
            hash: "1/2",
            mediaRoute: .selfHosted(headers: [:])
        )
        let serverAKey = try XCTUnwrap(AudioCacheKey(track: serverATrack))
        let serverBKey = try XCTUnwrap(AudioCacheKey(track: serverBTrack))
        XCTAssertEqual(Set([mainKey.stableIdentifier, serverAKey.stableIdentifier, serverBKey.stableIdentifier]).count, 3)

        // 编码解码往返保持作用域完整。
        let encoded = try JSONEncoder().encode(tgKey)
        let decoded = try JSONDecoder().decode(AudioCacheKey.self, from: encoded)
        XCTAssertEqual(decoded, tgKey)
    }

    func testSelfHostedRedirectPolicyStripsSensitiveAuthHeadersCrossHost() throws {
        let context = AudioResourceRequestContext(
            headers: ["Authorization": "Bearer topsecret", "Cookie": "sid=abc", "Referer": "https://tg.example.com/"],
            userAgent: "Neiro",
            bypassProxy: true,
            stripsAuthHeadersOnCrossHostRedirect: true
        )
        let dummyResponse = try XCTUnwrap(HTTPURLResponse(
            url: URL(string: "https://tg.example.com/api/media/stream/1/2")!,
            statusCode: 302,
            httpVersion: nil,
            headerFields: nil
        ))
        var original = URLRequest(url: URL(string: "https://tg.example.com/api/media/stream/1/2")!)
        original.setValue("bytes=0-1023", forHTTPHeaderField: "Range")

        let sameHost = AudioCacheRedirectPolicy.resolve(
            originalRequest: original,
            response: dummyResponse,
            newRequest: URLRequest(url: URL(string: "https://tg.example.com/cdn/1/2")!),
            context: context
        )
        XCTAssertEqual(sameHost.value(forHTTPHeaderField: "Authorization"), "Bearer topsecret")
        XCTAssertEqual(sameHost.value(forHTTPHeaderField: "Cookie"), "sid=abc")
        XCTAssertEqual(sameHost.value(forHTTPHeaderField: "Range"), "bytes=0-1023")
        XCTAssertEqual(sameHost.value(forHTTPHeaderField: "User-Agent"), "Neiro")

        let crossHost = AudioCacheRedirectPolicy.resolve(
            originalRequest: original,
            response: dummyResponse,
            newRequest: URLRequest(url: URL(string: "https://cdn-other.example.net/file.mp3")!),
            context: context
        )
        XCTAssertNil(crossHost.value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(crossHost.value(forHTTPHeaderField: "Cookie"))
        XCTAssertEqual(crossHost.value(forHTTPHeaderField: "Referer"), "https://tg.example.com/")
        XCTAssertEqual(crossHost.value(forHTTPHeaderField: "Range"), "bytes=0-1023")
    }

    func testClearWorksKeepsScopedSelfHostedCacheEntries() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("NeiroScopeCacheClear-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let cache = AudioDiskCache.makeForTesting(rootURL: root, availabilityProvider: { 10_000_000_000 })
        let mainKey = try XCTUnwrap(AudioCacheKey(workId: 1, hash: "1/2"))
        let selfHostedKey = try XCTUnwrap(
            AudioCacheKey.scoped(scope: "selfhosted:https://tg.example.com:443", workId: 1, hash: "1/2")
        )
        let byteRange = try XCTUnwrap(ByteRange(lower: 0, upper: 3))
        let payload = Data([1, 2, 3, 4])

        try cache.writeRange(key: mainKey, contentLength: 4, range: byteRange, data: payload)
        try cache.writeRange(key: selfHostedKey, contentLength: 4, range: byteRange, data: payload)

        try cache.clearWorks(workIds: [1])
        XCTAssertNil(try cache.manifest(for: mainKey), "主站清理应移除 scope == nil 的同名作品")
        XCTAssertNotNil(try cache.manifest(for: selfHostedKey), "主站清理不得误删自建域的同 workId 缓存")

        let serverAID = UUID(uuidString: "AAAAAAAA-1111-2222-3333-444444444444")!
        let serverBID = UUID(uuidString: "BBBBBBBB-1111-2222-3333-444444444444")!
        let sharedTrackA = AudioTrack(
            id: "a-581/1",
            title: "track.mp3",
            streamUrl: "https://cdn.example.com/audio/581/1.mp3",
            workId: 581,
            hash: "581/1",
            mediaRoute: .selfHosted(headers: [:]),
            selfHostedServerID: serverAID
        )
        let sharedTrackB = AudioTrack(
            id: "b-581/1",
            title: "track.mp3",
            streamUrl: "https://cdn.example.com/audio/581/1.mp3",
            workId: 581,
            hash: "581/1",
            mediaRoute: .selfHosted(headers: [:]),
            selfHostedServerID: serverBID
        )
        let sharedKeyA = try XCTUnwrap(AudioCacheKey(track: sharedTrackA))
        let sharedKeyB = try XCTUnwrap(AudioCacheKey(track: sharedTrackB))
        XCTAssertNotEqual(sharedKeyA.scope, sharedKeyB.scope)
        XCTAssertNotEqual(sharedKeyA.stableIdentifier, sharedKeyB.stableIdentifier)
    }

    func testGenericBinaryMIMETypeFallsBackToExtensionHintForSelfHostedStreams() throws {
        let opaqueURL = URL(string: "https://tg.example.com/api/media/stream/581/0")!
        let resolvedMP3 = audioContentTypeIdentifier(
            mime: "application/octet-stream",
            url: opaqueURL,
            extensionHint: "mp3"
        )
        XCTAssertEqual(resolvedMP3, UTType.mp3.identifier)

        let entry = SelfHostedDirectoryEntry(
            type: .audio,
            name: "深夜耳语无后缀",
            path: "SUZU/581/0",
            hash: "581/0",
            workId: nil,
            formatHint: "m4a",
            mediaStreamUrl: "/api/media/stream/581/0"
        )
        let track = try XCTUnwrap(entry.toAudioTrack(
            baseURL: URL(string: "https://tg.example.com")!,
            mediaRoute: .selfHosted(headers: [:]),
            directoryFolderName: "SUZU"
        ))
        XCTAssertEqual(track.formatHint, "m4a")
        let restored = StandbyTrackSnapshot(track: track, position: 15).toAudioTrack()
        XCTAssertEqual(restored.formatHint, "m4a")
    }
}
