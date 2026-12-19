import Foundation
import XCTest
@testable import Neiro

final class ExternalSiteProbeTests: XCTestCase {
    override func tearDown() {
        ProbeMockURLProtocol.registry.setHandler(nil)
        super.tearDown()
    }

    func testLargeHTMLPageProbeSucceedsWithoutFalseContentLengthFailure() async throws {
        let html = String(repeating: "<html><body>ok</body></html>", count: 4_000)
        let session = makeMockSession { request in
            let response = HTTPURLResponse(
                url: try XCTUnwrap(request.url),
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: [
                    "Content-Type": "text/html; charset=utf-8",
                    "Content-Length": "\(html.utf8.count)"
                ]
            )!
            return (response, Data(html.utf8))
        }

        let site = ExternalSourcePingItem(
            id: "jasmr",
            name: "JASMR",
            badgeText: "JM",
            checkURL: URL(string: "https://www.jasmr.net")!
        )
        let result = await NetworkRouteManager.probeExternalSite(site, session: session)
        let metric = try XCTUnwrap(result)
        XCTAssertTrue(metric.isOK)
    }

    func testChallengeWithoutVerifiedFallbackReportsFailure() async throws {
        let session = makeMockSession { request in
            let response = HTTPURLResponse(
                url: try XCTUnwrap(request.url),
                statusCode: 403,
                httpVersion: "HTTP/1.1",
                headerFields: ["cf-mitigated": "challenge"]
            )!
            return (response, Data())
        }

        let channel = ExternalSiteProbeChannel(
            makeRequest: { try ExternalSourceRequestFactory.makeGET($0, accept: "text/html,*/*") },
            makeRedirectDelegate: { nil },
            performOriginGETIfPreferred: { _ in nil },
            performFallbackIfVerified: { _ in nil },
            invalidateFallback: {}
        )
        let site = ExternalSourcePingItem(
            id: "hentai-asmr",
            name: "HENTAI-ASMR",
            badgeText: "HA",
            checkURL: URL(string: "https://hentaiasmr.moe")!
        )

        let result = await NetworkRouteManager.probeExternalSite(site, session: session, channelOverride: channel)
        let metric = try XCTUnwrap(result)
        XCTAssertFalse(metric.isOK)
    }

    func testVerifiedFallbackRecoversReachabilityAfterNativeTLSChallenge() async throws {
        let session = makeMockSession { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "cf_clearance=verified-token")
            XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "Mozilla/Test")
            let response = HTTPURLResponse(
                url: try XCTUnwrap(request.url),
                statusCode: 403,
                httpVersion: "HTTP/1.1",
                headerFields: ["cf-mitigated": "challenge"]
            )!
            return (response, Data())
        }

        let channel = ExternalSiteProbeChannel(
            makeRequest: { url in
                var request = try ExternalSourceRequestFactory.makeGET(url, accept: "text/html,*/*")
                request.setValue("Mozilla/Test", forHTTPHeaderField: "User-Agent")
                request.setValue("cf_clearance=verified-token", forHTTPHeaderField: "Cookie")
                return request
            },
            makeRedirectDelegate: { nil },
            performOriginGETIfPreferred: { _ in nil },
            performFallbackIfVerified: { url in
                let okResponse = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "text/html"]
                )!
                return (Data("<html><title>OK</title></html>".utf8), okResponse)
            },
            invalidateFallback: {}
        )
        let site = ExternalSourcePingItem(
            id: "japanese-asmr",
            name: "JAPANESE-ASMR",
            badgeText: "JA",
            checkURL: URL(string: "https://japaneseasmr.com")!
        )

        let result = await NetworkRouteManager.probeExternalSite(site, session: session, channelOverride: channel)
        let metric = try XCTUnwrap(result)
        XCTAssertTrue(metric.isOK)
    }

    func testPreferredChannelChallengeInvalidatesFallback() async throws {
        let invalidated = ProbeFlag()
        let session = makeMockSession { _ in
            XCTFail("首选同指纹通道已响应质询时不应继续发起原生回退请求")
            throw URLError(.badURL)
        }
        let channel = ExternalSiteProbeChannel(
            makeRequest: { try ExternalSourceRequestFactory.makeGET($0) },
            makeRedirectDelegate: { nil },
            performOriginGETIfPreferred: { url in
                let challenge = HTTPURLResponse(
                    url: url,
                    statusCode: 403,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["cf-mitigated": "challenge"]
                )!
                return (Data(), challenge)
            },
            performFallbackIfVerified: { _ in nil },
            invalidateFallback: { await invalidated.mark() }
        )
        let site = ExternalSourcePingItem(
            id: "hentai-asmr",
            name: "HENTAI-ASMR",
            badgeText: "HA",
            checkURL: URL(string: "https://hentaiasmr.moe")!
        )

        let result = await NetworkRouteManager.probeExternalSite(site, session: session, channelOverride: channel)
        let metric = try XCTUnwrap(result)
        XCTAssertFalse(metric.isOK)
        let didInvalidate = await invalidated.value
        XCTAssertTrue(didInvalidate)
    }

    func testChannelMappingCoversBothCloudflareSites() {
        XCTAssertNotNil(ExternalSiteProbeChannel.channel(for: "hentai-asmr"))
        XCTAssertNotNil(ExternalSiteProbeChannel.channel(for: "japanese-asmr"))
        XCTAssertNil(ExternalSiteProbeChannel.channel(for: "jasmr"))
        XCTAssertNil(ExternalSiteProbeChannel.channel(for: "asmrmoon"))
    }

    @MainActor
    func testRefreshVerifiedSiteLatencyOnlyClearsPreviousFailures() {
        let manager = NetworkRouteManager.shared
        let original = manager.externalLatencies
        let previousOffline = UserDefaults.standard.bool(forKey: APIClient.pureOfflineModeKey)
        defer {
            manager.cancelExternalMeasurement()
            manager.externalLatencies = original
            UserDefaults.standard.set(previousOffline, forKey: APIClient.pureOfflineModeKey)
        }

        // 置为纯离线仅验证清理逻辑，不在单元测试中触发真实外网探测。
        UserDefaults.standard.set(true, forKey: APIClient.pureOfflineModeKey)
        manager.externalLatencies = [
            "hentai-asmr": (0.42, false),
            "japanese-asmr": (0.18, true)
        ]

        manager.refreshVerifiedSiteLatencyIfFailed("hentai-asmr")
        manager.refreshVerifiedSiteLatencyIfFailed("japanese-asmr")
        XCTAssertNil(manager.externalLatencies["hentai-asmr"])
        XCTAssertEqual(manager.externalLatencies["japanese-asmr"]?.isOK, true)
    }

    private func makeMockSession(
        handler: @escaping @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)
    ) -> URLSession {
        ProbeMockURLProtocol.registry.setHandler(handler)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ProbeMockURLProtocol.self]
        return URLSession(configuration: config)
    }
}

private actor ProbeFlag {
    private(set) var value = false
    func mark() { value = true }
}

private final class ProbeHandlerRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?

    func setHandler(_ newValue: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?) {
        lock.withLock { handler = newValue }
    }

    func currentHandler() -> (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))? {
        lock.withLock { handler }
    }
}

private final class ProbeMockURLProtocol: URLProtocol, @unchecked Sendable {
    static let registry = ProbeHandlerRegistry()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.registry.currentHandler() else {
            client?.urlProtocol(self, didFailWithError: URLError(.unknown))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !data.isEmpty {
                client?.urlProtocol(self, didLoad: data)
            }
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
