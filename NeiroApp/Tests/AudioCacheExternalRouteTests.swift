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
}
