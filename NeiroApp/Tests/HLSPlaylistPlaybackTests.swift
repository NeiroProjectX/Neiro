import AVKit
import Foundation
import UIKit
import XCTest
@testable import Neiro

@MainActor
final class HLSPlaylistPlaybackTests: XCTestCase {
    func testURIRepairPreservesOriginalUnicodeBytesAndExistingSignatureEscapes() throws {
        let address = "https://media.example.test/日南/カ\u{3099} [01]/segment%20one.ts?sign=a%2Bb%3D&label=声&literal=50%"
        let source = playlist(address)
        let output = try XCTUnwrap(HLSPlaylistNormalizer.normalizedVODPlaylist(source, baseURL: baseURL))
        let normalized = try XCTUnwrap(String(data: output, encoding: .utf8))
            .components(separatedBy: "\n").first { $0.hasPrefix("https://") }
        let uri = try XCTUnwrap(normalized)
        XCTAssertTrue(uri.utf8.allSatisfy { $0 < 0x80 })
        XCTAssertTrue(uri.contains("%E3%82%AB%E3%82%99%20%5B01%5D"))
        XCTAssertFalse(uri.contains("%E3%82%AC"), "不能把 NFD 文件键改成 NFC")
        XCTAssertTrue(uri.contains("segment%20one.ts?sign=a%2Bb%3D"))
        XCTAssertFalse(uri.contains("%2520"))
        XCTAssertTrue(uri.hasSuffix("literal=50%25"))
        let decoded = try XCTUnwrap(uri.removingPercentEncoding)
        XCTAssertEqual(Array(decoded.utf8), Array(address.replacingOccurrences(of: "%20", with: " ")
            .replacingOccurrences(of: "%2B", with: "+").replacingOccurrences(of: "%3D", with: "=").utf8))
    }

    func testRelativeSegmentsAndURIAttributesResolveAgainstTheFinalManifestURL() throws {
        let source = Data("""
        #EXTM3U
        #EXT-X-VERSION:6
        #EXT-X-TARGETDURATION:6
        #EXT-X-MAP:URI="../init.mp4?sign=%2F"
        #EXT-X-KEY:METHOD=AES-128,URI="../秘密.key?sign=%3D"
        #EXTINF:6,
        副音声/segment 01.m4s
        #EXT-X-ENDLIST
        """.utf8)
        let output = try XCTUnwrap(HLSPlaylistNormalizer.normalizedVODPlaylist(source, baseURL: baseURL))
        let text = try XCTUnwrap(String(data: output, encoding: .utf8))
        XCTAssertTrue(text.contains(#"URI="https://media.example.test/init.mp4?sign=%2F""#))
        XCTAssertTrue(text.contains(#"URI="https://media.example.test/%E7%A7%98%E5%AF%86.key?sign=%3D""#))
        XCTAssertTrue(text.contains("https://media.example.test/folder/%E5%89%AF%E9%9F%B3%E5%A3%B0/segment%2001.m4s"))
    }

    func testCompliantVODMasterAndLivePlaylistsKeepTheirNativeAddress() throws {
        let inputs = [
            playlist("https://media.example.test/segment%20one.ts?sign=%2B"),
            Data("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=500000\n子清单.m3u8\n".utf8),
            Data("#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXTINF:6,\n直播.ts\n".utf8),
            Data("#EXTM3U\n#EXT-X-KEY:METHOD=SAMPLE-AES,URI=\"skd://license\"\n#EXTINF:6,\npart.ts\n#EXT-X-ENDLIST\n".utf8)
        ]
        for data in inputs {
            XCTAssertNil(try HLSPlaylistNormalizer.normalizedVODPlaylist(data, baseURL: baseURL))
        }
    }

    func testMalformedOversizedOrInsecureRepairedPlaylistsFailExplicitly() throws {
        for data in [Data("<html>Failure</html>".utf8), Data([0xFF]),
                     Data(repeating: 0x41, count: ExternalHTTPValidator.maximumBodyBytes + 1),
                     playlist("http://media.example.test/声.ts")] {
            XCTAssertThrowsError(try HLSPlaylistNormalizer.normalizedVODPlaylist(data, baseURL: baseURL))
        }
        let longName = String(repeating: "声", count: 100)
        let lines = (0..<2400).map { "#EXTINF:6,\nhttps://media.example.test/\(longName)/\($0).ts" }
        let source = Data((["#EXTM3U", "#EXT-X-TARGETDURATION:6"] + lines + ["#EXT-X-ENDLIST"]).joined(separator: "\n").utf8)
        let expanded = try XCTUnwrap(HLSPlaylistNormalizer.normalizedVODPlaylist(source, baseURL: baseURL))
        XCTAssertGreaterThan(expanded.count, ExternalHTTPValidator.maximumBodyBytes,
                             "真实第二样本转义后超过 2 MiB，不能沿用原始清单上限")
        XCTAssertLessThanOrEqual(expanded.count, HLSPlaylistNormalizer.maximumNormalizedBytes)
    }

    func testLoopbackServesOnlyTheSessionManifestWithHEADAndRange() async throws {
        let expected = try XCTUnwrap(HLSPlaylistNormalizer.normalizedVODPlaylist(playlist("声.ts"), baseURL: baseURL))
        let playback = try await HLSPlaylistPlayback.serving(playlist: expected)
        defer { playback.stop() }
        XCTAssertEqual(playback.url.host, "127.0.0.1")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        let (body, response) = try await session.data(from: playback.url)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(body, expected)

        var request = URLRequest(url: playback.url)
        request.httpMethod = "HEAD"
        let (headBody, head) = try await session.data(for: request)
        XCTAssertTrue(headBody.isEmpty)
        XCTAssertEqual((head as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Length"), String(expected.count))

        request.httpMethod = "GET"
        request.setValue("bytes=0-31", forHTTPHeaderField: "Range")
        let (rangeBody, range) = try await session.data(for: request)
        XCTAssertEqual((range as? HTTPURLResponse)?.statusCode, 206)
        XCTAssertEqual(rangeBody, expected.prefix(32))
        XCTAssertEqual((range as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Range"), "bytes 0-31/\(expected.count)")

        request.setValue("bytes=999999-", forHTTPHeaderField: "Range")
        let (_, invalidRange) = try await session.data(for: request)
        XCTAssertEqual((invalidRange as? HTTPURLResponse)?.statusCode, 416)
        request.setValue(nil, forHTTPHeaderField: "Range")
        request.httpMethod = "POST"
        let (_, rejectedMethod) = try await session.data(for: request)
        XCTAssertEqual((rejectedMethod as? HTTPURLResponse)?.statusCode, 405)
        let (_, missingPath) = try await session.data(from: playback.url.deletingLastPathComponent().appendingPathComponent("other.m3u8"))
        XCTAssertEqual((missingPath as? HTTPURLResponse)?.statusCode, 404)

        playback.stop()
        do {
            _ = try await session.data(from: playback.url)
            XCTFail("结束播放后本机资源仍可访问")
        } catch {
            XCTAssertTrue(error is URLError)
        }
    }

    func testPreparationUsesSourceHeadersAndFetchesOnlyTheManifest() async throws {
        let fixture = HLSFixtureURLProtocol.install(data: playlist("声.ts"))
        defer { fixture.session.invalidateAndCancel(); HLSFixtureURLProtocol.remove(fixture.url) }
        let context = SourceRequestContext(userAgent: "Neiro-HLS-Test", referer: nil,
                                          additionalHeaders: ["X-Source": "fixture"])
        let playback = try await HLSPlaylistPlayback.prepare(url: fixture.url, context: context, session: fixture.session)
        defer { playback.stop() }
        XCTAssertEqual(playback.url.host, "127.0.0.1")
        let requests = HLSFixtureURLProtocol.requests(for: fixture.url)
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.url, fixture.url)
        XCTAssertEqual(requests.first?.value(forHTTPHeaderField: "User-Agent"), "Neiro-HLS-Test")
        XCTAssertEqual(requests.first?.value(forHTTPHeaderField: "X-Source"), "fixture")
        XCTAssertNil(requests.first?.value(forHTTPHeaderField: "Referer"))
        XCTAssertNil(requests.first?.value(forHTTPHeaderField: "Authorization"))
    }

    /// 保留官方 VOD 的时间信息，在真实 AVKit 宿主中播放；只缓冲开头，推进时间后立即关闭。
    /// 不跳过 CDN 或播放失败：必须实际经过 prepare、loopback 和 AVPlayer 后推进时间。
    func testNativeAVPlayerPlaysTheRepairedPlaylistWithAppleSampleSegment() async throws {
        let reference = URL(string: "https://devstreaming-cdn.apple.com/videos/streaming/examples/img_bipbop_adv_example_ts/v2/prog_index.m3u8")!
        let fixture = HLSFixtureURLProtocol.install(data: try await appleVODFixture(reference))
        defer { fixture.session.invalidateAndCancel(); HLSFixtureURLProtocol.remove(fixture.url) }
        let playback = try await HLSPlaylistPlayback.prepare(url: fixture.url, context: .external, session: fixture.session)
        defer { playback.stop() }
        XCTAssertEqual(playback.url.host, "127.0.0.1", "必须验证实际修正清单的 loopback 路径")

        let repaired = try await probeNativePlayback(playback.url, label: "repaired VOD")
        record(repaired)
        if !repaired.seconds.isFinite || repaired.seconds < 0.2 || repaired.status != .readyToPlay {
            // 对照只帮助定位原生环境、夹具或传输错误；它不能替代下面对修复链路的断言。
            record(try await probeNativePlayback(reference, label: "original Apple VOD control"))
        }
        XCTAssertEqual(repaired.status, .readyToPlay, repaired.diagnostics)
        XCTAssertGreaterThanOrEqual(repaired.seconds, 0.2, repaired.diagnostics)
    }

    private func appleVODFixture(_ url: URL) async throws -> Data {
        let session = ExternalSourceRequestFactory.makeSession()
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: ExternalSourceRequestFactory.makeGET(url))
        try ExternalHTTPValidator.validate(response)
        let text = try ExternalHTTPValidator.decodeText(data)
        let finalURL = try XCTUnwrap(response.url)
        var insertedIRI = false
        let lines = try text.components(separatedBy: "\n").map { line -> String in
            let line = line.hasSuffix("\r") ? String(line.dropLast()) : line
            guard !line.isEmpty, !line.hasPrefix("#") else { return line }
            let resource = try XCTUnwrap(URL(string: line, relativeTo: finalURL)?.absoluteURL)
            var address = resource.absoluteString
            if !insertedIRI {
                address += "?label=カ\u{3099}"
                insertedIRI = true
            }
            return address
        }
        XCTAssertTrue(insertedIRI, "官方 VOD 夹具缺少媒体分片")
        XCTAssertTrue(lines.contains("#EXT-X-ENDLIST"))
        return Data(lines.joined(separator: "\n").utf8)
    }

    private struct NativePlaybackProbe {
        let label: String
        let status: AVPlayerItem.Status
        let seconds: Double
        let diagnostics: String
    }

    private func probeNativePlayback(_ url: URL, label: String) async throws -> NativePlaybackProbe {
        let audioSession = AVAudioSession.sharedInstance()
        let originalCategory = audioSession.category
        let originalMode = audioSession.mode
        let originalOptions = audioSession.categoryOptions
        addTeardownBlock {
            try audioSession.setActive(false, options: .notifyOthersOnDeactivation)
            try audioSession.setCategory(originalCategory, mode: originalMode, options: originalOptions)
        }
        try audioSession.setCategory(.playback, mode: .moviePlayback)
        try audioSession.setActive(true)

        let asset = AVURLAsset(url: url, options: [AVURLAssetHTTPUserAgentKey: ExternalSourceRequestFactory.userAgent])
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 1
        let player = AVPlayer(playerItem: item)
        player.isMuted = true

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let previousKeyWindow = scene.windows.first { $0.isKeyWindow }
        let host = AVPlayerViewController()
        host.player = player
        host.showsPlaybackControls = false
        let window = UIWindow(windowScene: scene)
        window.frame = scene.coordinateSpace.bounds
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()
        defer {
            player.pause()
            host.player = nil
            player.replaceCurrentItem(with: nil)
            window.isHidden = true
            window.rootViewController = nil
            previousKeyWindow?.makeKey()
        }

        var snapshots = [playbackSnapshot(player, host: host, phase: "attached")]
        let deadline = ProcessInfo.processInfo.systemUptime + 20
        while item.status == .unknown, ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        snapshots.append(playbackSnapshot(player, host: host, phase: "ready"))
        var assetDuration = "not loaded"
        if item.status == .readyToPlay {
            do { assetDuration = String((try await asset.load(.duration)).seconds) }
            catch { assetDuration = "load failed: \(error)" }
            player.play()
        }
        snapshots.append(playbackSnapshot(player, host: host, phase: "play requested"))
        while item.status != .failed, ProcessInfo.processInfo.systemUptime < deadline {
            if item.status == .readyToPlay, player.currentTime().seconds >= 0.2 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        snapshots.append(playbackSnapshot(player, host: host, phase: "finished"))
        let errors = item.errorLog()?.events.map {
            "domain=\($0.errorDomain) code=\($0.errorStatusCode) comment=\($0.errorComment ?? "nil")"
        }.joined(separator: "\n") ?? "none"
        let access = item.accessLog()?.events.map {
            "bytes=\($0.numberOfBytesTransferred) "
                + "startOffset=\($0.playbackStartOffset) stalls=\($0.numberOfStalls) bitrate=\($0.observedBitrate)"
        }.joined(separator: "\n") ?? "none"
        let diagnostics = "\(label)\n" + snapshots.joined(separator: "\n")
            + "\nassetDuration=\(assetDuration) itemError=\(String(describing: item.error))"
            + "\nerrorLog:\n\(errors)\naccessLog:\n\(access)"
        return NativePlaybackProbe(label: label, status: item.status,
                                   seconds: player.currentTime().seconds, diagnostics: diagnostics)
    }

    private func playbackSnapshot(_ player: AVPlayer, host: AVPlayerViewController, phase: String) -> String {
        let item = player.currentItem
        let loaded = item?.loadedTimeRanges.map { "\($0.timeRangeValue.start.seconds)+\($0.timeRangeValue.duration.seconds)" } ?? []
        return "\(phase): status=\(item?.status.rawValue ?? -1) time=\(player.currentTime().seconds) "
            + "rate=\(player.rate) timeControl=\(player.timeControlStatus.rawValue) "
            + "waiting=\(player.reasonForWaitingToPlay?.rawValue ?? "nil") duration=\(item?.duration.seconds ?? .nan) "
            + "hostVisible=\(host.viewIfLoaded?.window != nil) readyForDisplay=\(host.isReadyForDisplay) loaded=\(loaded)"
    }

    private func record(_ probe: NativePlaybackProbe) {
        print("HLS native playback diagnostic: \(probe.diagnostics)")
        let attachment = XCTAttachment(string: probe.diagnostics)
        attachment.name = probe.label
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private var baseURL: URL { URL(string: "https://media.example.test/folder/index.m3u8?sign=root")! }

    private func playlist(_ segment: String) -> Data {
        Data("#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:6\n#EXTINF:6,\n\(segment)\n#EXT-X-ENDLIST\n".utf8)
    }
}

private final class HLSFixtureURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var fixtures: [URL: Data] = [:]
    private static var received: [URL: [URLRequest]] = [:]

    static func install(data: Data) -> (url: URL, session: URLSession) {
        let url = URL(string: "https://hls-fixture.invalid/\(UUID().uuidString)/index.m3u8")!
        lock.lock()
        fixtures[url] = data
        received[url] = []
        lock.unlock()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HLSFixtureURLProtocol.self]
        return (url, URLSession(configuration: configuration))
    }

    static func remove(_ url: URL) {
        lock.lock()
        fixtures.removeValue(forKey: url)
        received.removeValue(forKey: url)
        lock.unlock()
    }

    static func requests(for url: URL) -> [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return received[url] ?? []
    }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "hls-fixture.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        Self.lock.lock()
        let data = Self.fixtures[url]
        Self.received[url, default: []].append(request)
        Self.lock.unlock()
        guard let data, let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/vnd.apple.mpegurl", "Content-Length": String(data.count)]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
