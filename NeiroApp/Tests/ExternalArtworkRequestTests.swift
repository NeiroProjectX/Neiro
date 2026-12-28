import Combine
import SwiftUI
import XCTest
@testable import Neiro

@MainActor
final class ExternalArtworkRequestTests: XCTestCase {
    func testExternalProfileWithoutFallbackYieldsNilArtwork() async throws {
        XCTAssertNil(AListInstanceProfile.asmrGay.fallbackCoverURL)
        XCTAssertNil(AListInstanceProfile.rainyAsmr.fallbackCoverURL)
        let placeholder = UIImage(named: "NeiroLogo")
        XCTAssertNotNil(placeholder)
    }

    func testBundledArtworkLoaderRejectsUnrelatedLocalFiles() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("private-cover.jpg")
        do {
            _ = try await ImageLoader.imageData(for: URLRequest(url: url), session: ImageLoader.imageSession)
            XCTFail("封面加载不能读取应用资源目录以外的本地文件")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .noPermissionsToReadFile)
        }
    }

    func testFilledArtworkCropsAroundCenterAndCoversEveryEdge() throws {
        // 100×116（纵横比 0.86）在常规铺满裁切区间内，4:3 容器居中缩放后仅露出中间绿色带（y = 20.5...95.5）。
        let source = UIGraphicsImageRenderer(size: CGSize(width: 100, height: 116)).image { renderer in
            UIColor.red.setFill()
            renderer.fill(CGRect(x: 0, y: 0, width: 100, height: 18))
            UIColor.green.setFill()
            renderer.fill(CGRect(x: 0, y: 18, width: 100, height: 80))
            UIColor.blue.setFill()
            renderer.fill(CGRect(x: 0, y: 98, width: 100, height: 18))
        }
        let url = try XCTUnwrap(URL(string: "https://artwork.invalid/centered-crop.jpg"))
        let content = WorkArtworkImage(url: url, isExternal: true,
                                  initialImage: RemoteImageSeed(url: url, image: source))
            .frame(width: 240, height: 180)
            .background(Color.gray)
        let renderer = ImageRenderer(content: content)
        renderer.scale = 1
        let image = try XCTUnwrap(renderer.uiImage)
        let cgImage = try XCTUnwrap(image.cgImage)
        XCTAssertEqual(cgImage.width, 240)
        XCTAssertEqual(cgImage.height, 180)
        var pixels = [UInt8](repeating: 0, count: cgImage.width * cgImage.height * 4)
        try pixels.withUnsafeMutableBytes { bytes in
            let context = try XCTUnwrap(CGContext(
                data: bytes.baseAddress, width: cgImage.width, height: cgImage.height,
                bitsPerComponent: 8, bytesPerRow: cgImage.width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height))
        }
        for (x, y) in [(4, 4), (235, 4), (4, 175), (235, 175), (120, 90)] {
            let offset = (y * cgImage.width + x) * 4
            XCTAssertLessThan(pixels[offset], 40, "裁剪必须居中，不能保留原图顶部红色")
            XCTAssertGreaterThan(pixels[offset + 1], 220, "封面必须铺满，不能露出灰色背景")
            XCTAssertLessThan(pixels[offset + 2], 40, "裁剪必须居中，不能偏到原图底部蓝色")
            XCTAssertGreaterThan(pixels[offset + 3], 240)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = "external-artwork-centered-fill"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testArtworkUsesTrackRouteWithoutCopyingAudioHeaders() throws {
        let url = try XCTUnwrap(URL(string: "https://images.invalid/cover.jpg"))
        let external = AudioTrack(id: "external", title: "Track", streamUrl: "https://media.invalid/1.mp3",
                                  mediaRoute: .external(ExternalMediaRoute(
                                    headers: ["Referer": "https://media.invalid/", "X-Media-Token": "audio-only"],
                                    userAgent: "media-agent", supportsByteRangeCache: false,
                                    supportsAudioEffects: false, requiresPerPlaybackResolution: false)))
        let official = AudioTrack(id: "official", title: "Track", streamUrl: "https://media.invalid/2.mp3",
                                  mediaRoute: .asmrOne)

        let externalRequest = ImageLoader.makeImageRequest(url, sourceContext: external.imageRequestContext)
        XCTAssertEqual(externalRequest.value(forHTTPHeaderField: "User-Agent"), ExternalSourceRequestFactory.userAgent)
        XCTAssertNil(externalRequest.value(forHTTPHeaderField: "Referer"))
        XCTAssertNil(externalRequest.value(forHTTPHeaderField: "X-Media-Token"))
        XCTAssertNil(externalRequest.value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(externalRequest.value(forHTTPHeaderField: "Cookie"))

        let officialRequest = ImageLoader.makeImageRequest(url, sourceContext: official.imageRequestContext)
        XCTAssertEqual(officialRequest.value(forHTTPHeaderField: "Referer"), AudioPlayerService.asmrOneReferer)
        XCTAssertEqual(officialRequest.value(forHTTPHeaderField: "User-Agent"), APIClient.browserUserAgent)
        XCTAssertFalse(ImageLoader.imageSession.configuration.httpShouldSetCookies)
        XCTAssertNil(ImageLoader.imageSession.configuration.httpCookieStorage)
        XCTAssertNil(ImageLoader.imageSession.configuration.urlCredentialStorage)

        var reusedRequest = officialRequest
        SourceRequestContext.external.apply(to: &reusedRequest)
        XCTAssertNil(reusedRequest.value(forHTTPHeaderField: "Referer"), "改为外源时不能保留旧来源的 Referer")
    }

    func testSameURLReloadsForNewSourceAndKeepsSeparateMemoryEntries() async throws {
        let url = try XCTUnwrap(URL(string: "https://artwork.invalid/\(UUID().uuidString).png"))
        let imageData = UIGraphicsImageRenderer(size: CGSize(width: 12, height: 12)).pngData { renderer in
            UIColor.red.setFill()
            renderer.fill(CGRect(x: 0, y: 0, width: 12, height: 12))
        }
        ArtworkFixtureProtocol.registry.register(url: url, data: imageData)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ArtworkFixtureProtocol.self]
        let session = URLSession(configuration: configuration)
        let loader = ImageLoader(session: session)
        defer {
            loader.cancel()
            session.invalidateAndCancel()
            ArtworkFixtureProtocol.registry.remove(url: url)
        }

        await load(loader, url: url, context: .asmrOne)
        await load(loader, url: url, context: .external)
        let custom = SourceRequestContext(userAgent: "cover-agent", referer: "https://covers.invalid/",
                                          additionalHeaders: ["X-Cover-Version": "2"])
        await load(loader, url: url, context: custom)

        let requests = ArtworkFixtureProtocol.registry.requests(for: url)
        XCTAssertEqual(requests.count, 3, "URL 和尺寸不变，但来源或请求头变化必须重新加载")
        guard requests.count == 3 else { return }
        XCTAssertEqual(requests[0].value(forHTTPHeaderField: "Referer"), AudioPlayerService.asmrOneReferer)
        XCTAssertNil(requests[1].value(forHTTPHeaderField: "Referer"))
        XCTAssertEqual(requests[2].value(forHTTPHeaderField: "X-Cover-Version"), "2")
        XCTAssertEqual(requests[2].value(forHTTPHeaderField: "User-Agent"), "cover-agent")
        XCTAssertEqual(loader.imageRequest, SourceImageRequest(url: url, context: custom))

        await load(loader, url: url, context: .asmrOne)
        XCTAssertEqual(ArtworkFixtureProtocol.registry.requests(for: url).count, 3,
                       "回到官方来源可复用官方缓存，不能被外源版本覆盖")
        XCTAssertEqual(loader.imageRequest, SourceImageRequest(url: url, context: .asmrOne))
    }

    func testDiskCacheDoesNotReuseAnotherSourcesResponseForTheSameURL() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cache = ImageDiskCache(directory: directory)
        defer {
            do { try FileManager.default.removeItem(at: directory) }
            catch { XCTFail("无法清理图片缓存测试目录：\(error)") }
        }
        let url = try XCTUnwrap(URL(string: "https://shared.invalid/cover.png"))
        let epoch = await cache.currentWriteEpoch()
        let official = Data([1, 2, 3])
        let external = Data([4, 5, 6])
        await cache.write(url, data: official, expectedEpoch: epoch)
        let missingExternal = await cache.read(url, sourceContext: .external)
        XCTAssertNil(missingExternal)
        await cache.write(url, data: external, expectedEpoch: epoch, sourceContext: .external)
        let officialResult = await cache.read(url)
        let externalResult = await cache.read(url, sourceContext: .external)
        XCTAssertEqual(officialResult, official)
        XCTAssertEqual(externalResult, external)

        let custom = SourceRequestContext(userAgent: "another-agent", referer: nil, additionalHeaders: [:])
        let missingCustom = await cache.read(url, sourceContext: custom)
        XCTAssertNil(missingCustom)
    }

    func testRemoteImageTaskIdentityIncludesSourceAndHeaders() throws {
        let url = try XCTUnwrap(URL(string: "https://images.invalid/cover.jpg"))
        let size = CGSize(width: 80, height: 60)
        let official = ImageDecodeRequest(url: url, pointSize: size, scale: 2, mode: .fit)
        let external = ImageDecodeRequest(url: url, pointSize: size, scale: 2, mode: .fit,
                                          sourceContext: .external)
        XCTAssertNotEqual(official, external)
        XCTAssertNotEqual(official.cacheKey, external.cacheKey)
        let first = SourceRequestContext(userAgent: "cover-agent", referer: nil,
                                         additionalHeaders: ["X-A": "one", "X-B": "two"])
        let reordered = SourceRequestContext(userAgent: "cover-agent", referer: nil,
                                             additionalHeaders: ["X-B": "two", "X-A": "one"])
        XCTAssertEqual(SourceImageRequest(url: url, context: first).cacheIdentity,
                       SourceImageRequest(url: url, context: reordered).cacheIdentity)
    }

    func testAListFallbackArtworkMatchesMountAndRecordsShortCircuitFailures() throws {
        let moonMount = SourceMountIdentity(
            providerID: ExternalSourceID.alistProvider,
            instanceID: ExternalSourceID.alistMoonInstance,
            rawWorkKey: "moon/1",
            catalogRJ: nil,
            sourcePageURL: nil,
            coverURL: URL(string: "https://asmrmoon.com/img/cover.jpeg")
        )
        let gayMount = SourceMountIdentity(
            providerID: ExternalSourceID.alistProvider,
            instanceID: ExternalSourceID.alistGayInstance,
            rawWorkKey: "gay/1",
            catalogRJ: nil,
            sourcePageURL: nil,
            coverURL: nil
        )
        let rainyMount = SourceMountIdentity(
            providerID: ExternalSourceID.alistProvider,
            instanceID: ExternalSourceID.alistRainyAsmrInstance,
            rawWorkKey: "Fansly/alekirser",
            catalogRJ: nil,
            sourcePageURL: nil,
            coverURL: nil
        )
        XCTAssertEqual(ExternalFallbackArtwork.assetName(forProviderID: moonMount.providerID, instanceID: moonMount.instanceID), "NeiroLogo")
        XCTAssertEqual(ExternalFallbackArtwork.assetName(forProviderID: gayMount.providerID, instanceID: gayMount.instanceID), "AsmrGayLogo")
        XCTAssertEqual(ExternalFallbackArtwork.assetName(forProviderID: rainyMount.providerID, instanceID: rainyMount.instanceID), "RainyAsmrLogo")
        XCTAssertNotNil(ExternalFallbackArtwork.image(for: moonMount))
        XCTAssertNotNil(ExternalFallbackArtwork.image(for: gayMount))
        XCTAssertNotNil(ExternalFallbackArtwork.image(for: rainyMount))

        let failedURL = try XCTUnwrap(URL(string: "https://artwork.invalid/recent-failure-\(UUID().uuidString).jpg"))
        let req = SourceImageRequest(url: failedURL, context: .external)
        let now = Date()
        ImageLoader.recordRecentFailure(for: req, now: now)
        XCTAssertTrue(ImageLoader.hasRecentFailure(for: req, now: now.addingTimeInterval(5)))
        XCTAssertFalse(ImageLoader.hasRecentFailure(for: req, now: now.addingTimeInterval(20)))
        ImageLoader.recordRecentFailure(for: req, now: now)
        ImageLoader.clearRecentFailure(for: req)
        XCTAssertFalse(ImageLoader.hasRecentFailure(for: req, now: now.addingTimeInterval(1)))
    }

    private func load(_ loader: ImageLoader, url: URL, context: SourceRequestContext) async {
        let loaded = expectation(description: "图片按指定来源加载完成")
        let subscription = loader.$image.dropFirst().compactMap { $0 }.prefix(1).sink { _ in
            loaded.fulfill()
        }
        defer { subscription.cancel() }
        loader.load(url, targetPointSize: CGSize(width: 12, height: 12), sourceContext: context)
        await fulfillment(of: [loaded], timeout: 5)
        XCTAssertFalse(loader.failed)
        XCTAssertNotNil(loader.image)
    }
}

private final class ArtworkFixtureRegistry: @unchecked Sendable {
    private struct Fixture {
        let data: Data
        var requests: [URLRequest] = []
    }
    private let lock = NSLock()
    private var fixtures: [URL: Fixture] = [:]

    func register(url: URL, data: Data) {
        lock.lock()
        defer { lock.unlock() }
        fixtures[url] = Fixture(data: data)
    }

    func remove(url: URL) {
        lock.lock()
        defer { lock.unlock() }
        fixtures.removeValue(forKey: url)
    }

    func response(for request: URLRequest) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        guard let url = request.url, var fixture = fixtures[url] else { return nil }
        fixture.requests.append(request)
        fixtures[url] = fixture
        return fixture.data
    }

    func requests(for url: URL) -> [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return fixtures[url]?.requests ?? []
    }
}

private final class ArtworkFixtureProtocol: URLProtocol, @unchecked Sendable {
    static let registry = ArtworkFixtureRegistry()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let data = Self.registry.response(for: request),
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": "image/png"]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
