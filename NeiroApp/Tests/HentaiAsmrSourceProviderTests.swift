import Foundation
import XCTest
@testable import Neiro

@MainActor
final class HentaiAsmrSourceProviderTests: XCTestCase {
    func testBrowseRequestsLatestPageWithEmbeddedMetadata() async throws {
        let (provider, fixture, session) = makeProvider(responses: [
            "GET /wp-json/wp/v2/posts": .json(Self.listJSON, total: 7)
        ])
        defer { session.invalidateAndCancel(); HentaiAsmrFixtureURLProtocol.remove(fixture) }

        let page = try await provider.browse(page: 2, pageSize: 2)

        XCTAssertEqual(page.page, 2)
        XCTAssertEqual(page.pageSize, 2)
        XCTAssertEqual(page.totalCount, 7)
        XCTAssertEqual(page.items.compactMap { $0.sourceMount?.rawWorkKey }, ["post:42", "post:41"])
        XCTAssertEqual(page.items.first?.title, "Newest & calm")
        XCTAssertEqual(page.items.first?.externalMetadata?.genres, ["ASMR", "日常"])
        XCTAssertEqual(page.items.first?.externalMetadata?.publishedDate, "2026-10-08T10:00:00")
        XCTAssertEqual(page.items.last?.externalMetadata?.publishedDate, "2026-10-07T10:00:00",
                       "只有发布日期时也保留可展示的元数据")
        XCTAssertNil(page.items.first?.externalMetadata?.releaseDate, "站点发布日期不是商品发售日")
        XCTAssertNil(page.items.first?.externalMetadata?.price)
        XCTAssertNil(page.items.first?.externalMetadata?.rating)
        XCTAssertEqual(fixture.requests.count, 1, "列表元数据来自同一响应，不逐卡补请求")
        let request = try XCTUnwrap(fixture.requests.first)
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.url?.host, "hentaiasmr.moe")
        XCTAssertEqual(request.url?.path, "/wp-json/wp/v2/posts")
        let parameters = query(request)
        XCTAssertEqual(parameters["page"], "2")
        XCTAssertEqual(parameters["per_page"], "2")
        XCTAssertEqual(parameters["_embed"], "1")
        XCTAssertEqual(parameters["orderby"], "date")
        XCTAssertEqual(parameters["order"], "desc")
        XCTAssertNil(parameters["search"])
        XCTAssertNil(parameters["slug"])
        XCTAssertNil(parameters["_fields"], "不能通过 _fields 丢掉嵌入的标签和封面")
    }

    func testKeywordSearchKeepsMetadataWithoutAdditionalRequests() async throws {
        let (provider, fixture, session) = makeProvider(responses: [
            "GET /wp-json/wp/v2/posts": .json(Self.listJSON, total: 2)
        ])
        defer { session.invalidateAndCancel(); HentaiAsmrFixtureURLProtocol.remove(fixture) }

        let page = try await provider.search(keyword: "  calm & quiet  ", page: 1, pageSize: 20)

        XCTAssertEqual(page.items.first?.externalMetadata?.genres, ["ASMR", "日常"])
        XCTAssertEqual(page.items.first?.externalMetadata?.publishedDate, "2026-10-08T10:00:00")
        XCTAssertEqual(fixture.requests.count, 1)
        let parameters = query(try XCTUnwrap(fixture.requests.first))
        XCTAssertEqual(parameters["search"], "calm & quiet")
        XCTAssertEqual(parameters["_embed"], "1")
        XCTAssertNil(parameters["slug"])
    }

    func testRJSearchUsesExactSlug() async throws {
        let (provider, fixture, session) = makeProvider(responses: [
            "GET /wp-json/wp/v2/posts": .json(Self.listJSON, total: 2)
        ])
        defer { session.invalidateAndCancel(); HentaiAsmrFixtureURLProtocol.remove(fixture) }

        _ = try await provider.search(keyword: " rj01728828\n", page: 1, pageSize: 20)

        let parameters = query(try XCTUnwrap(fixture.requests.first))
        XCTAssertEqual(parameters["slug"], "rj01728828")
        XCTAssertNil(parameters["search"])
    }

    func testBrowseWithoutOptionalMetadataLeavesMetadataAbsent() async throws {
        let (provider, fixture, session) = makeProvider(responses: [
            "GET /wp-json/wp/v2/posts": .json(#"[{"id":42,"title":{"rendered":"Untitled metadata"}}]"#, total: 1)
        ])
        defer { session.invalidateAndCancel(); HentaiAsmrFixtureURLProtocol.remove(fixture) }

        let page = try await provider.browse(page: 1, pageSize: 20)

        XCTAssertEqual(page.items.count, 1)
        XCTAssertNil(page.items.first?.externalMetadata)
    }

    func testDetailEnrichmentKeepsPublishedDateAndGenres() async throws {
        let (provider, fixture, session) = makeProvider(responses: [
            "GET /wp-json/wp/v2/posts": .json("[\(Self.postJSON)]", total: 1),
            "GET /maniax/product/info/ajax": .json("""
            {"RJ01728828":{"price":500,"official_price":1000,"is_sale":true,"discount_rate":50,
              "rate_average_2dp":4.25,"rate_count":12,"dl_count":30,"regist_date":"2026-10-01 00:00:00"}}
            """)
        ])
        defer { session.invalidateAndCancel(); HentaiAsmrFixtureURLProtocol.remove(fixture) }
        let ref = SourceWorkRef(descriptor: provider.descriptor, rawWorkKey: "post:42")

        let work = try await provider.fetchWork(ref: ref)

        XCTAssertEqual(work.externalMetadata?.genres, ["ASMR", "日常"])
        XCTAssertEqual(work.externalMetadata?.publishedDate, "2026-10-08T10:00:00")
        XCTAssertEqual(work.externalMetadata?.releaseDate, "2026-10-01 00:00:00")
        XCTAssertEqual(work.externalMetadata?.price, 500)
        XCTAssertEqual(work.externalMetadata?.strikethroughPrice, 1000)
        XCTAssertEqual(work.externalMetadata?.rating, 4.25)
        XCTAssertEqual(fixture.requests.count, 2)
        let request = try XCTUnwrap(fixture.requests.last)
        XCTAssertEqual(request.url?.host, "www.dlsite.com")
        XCTAssertEqual(query(request)["product_id"], "RJ01728828")
    }

    func testFailedDetailEnrichmentKeepsListMetadata() async throws {
        let (provider, fixture, session) = makeProvider(responses: [
            "GET /wp-json/wp/v2/posts": .json("[\(Self.postJSON)]", total: 1),
            "GET /maniax/product/info/ajax": .status(503)
        ])
        defer { session.invalidateAndCancel(); HentaiAsmrFixtureURLProtocol.remove(fixture) }
        let ref = SourceWorkRef(descriptor: provider.descriptor, rawWorkKey: "post:42")

        let work = try await provider.fetchWork(ref: ref)

        XCTAssertEqual(work.externalMetadata?.genres, ["ASMR", "日常"])
        XCTAssertEqual(work.externalMetadata?.publishedDate, "2026-10-08T10:00:00")
        XCTAssertNil(work.externalMetadata?.price)
        XCTAssertNil(work.externalMetadata?.releaseDate)
    }

    func testBrowseRejectsInvalidPaginationBeforeRequesting() async {
        let (provider, fixture, session) = makeProvider(responses: [:])
        defer { session.invalidateAndCancel(); HentaiAsmrFixtureURLProtocol.remove(fixture) }

        for (page, size) in [(0, 20), (1, 0), (1, 101)] {
            do {
                _ = try await provider.browse(page: page, pageSize: size)
                XCTFail("非法分页不能伪装成空列表")
            } catch {
                XCTAssertEqual(error as? ExternalSourceError, .invalidResponse)
            }
        }
        XCTAssertTrue(fixture.requests.isEmpty)
    }

    func testBrowseDoesNotInventTotalFromCurrentPageWhenHeaderIsMissing() async {
        let (provider, fixture, session) = makeProvider(responses: [
            "GET /wp-json/wp/v2/posts": .json(Self.listJSON)
        ])
        defer { session.invalidateAndCancel(); HentaiAsmrFixtureURLProtocol.remove(fixture) }
        do {
            _ = try await provider.browse(page: 1, pageSize: 20)
            XCTFail("本页作品数不能成为列表总数")
        } catch {
            XCTAssertEqual(error as? ExternalSourceError,
                           .malformedResponse(endpoint: "/wp-json/wp/v2/posts", field: "X-WP-Total"))
        }
    }

    func testProbeStopsAfterConsecutive404sAndCachesDiscoveredTracks() async throws {
        let (provider, fixture, session) = makeProvider(responses: [
            "GET /wp-json/wp/v2/posts": .json(#"[{"id":42}]"#),
            "HEAD /mf/42/1.mp3": .status(200),
            "HEAD /mf/42/2.mp3": .status(404),
            "HEAD /mf/42/3.mp3": .status(206),
            "HEAD /mf/42/4.mp3": .status(404),
            "HEAD /mf/42/5.mp3": .status(404)
        ])
        defer { session.invalidateAndCancel(); HentaiAsmrFixtureURLProtocol.remove(fixture) }
        let ref = SourceWorkRef(descriptor: provider.descriptor, rawWorkKey: "post:42")

        let tracks = try await provider.fetchTracks(ref: ref)

        XCTAssertEqual(tracks.compactMap { $0.sourceTrackMount?.rawTrackKey },
                       ["post:42/track:1", "post:42/track:3"])
        XCTAssertEqual(headPaths(fixture), (1...5).map { "/mf/42/\($0).mp3" })
        let requestCount = fixture.requests.count
        let cached = try await provider.fetchTracks(ref: ref)
        XCTAssertEqual(cached, tracks)
        XCTAssertEqual(fixture.requests.count, requestCount)
    }

    func testProbeProtectionErrorsDoNotCachePartialTracks() async throws {
        for blockedStatus in [401, 403, 429, 503] {
            let (provider, fixture, session) = makeProvider(responses: [
                "GET /wp-json/wp/v2/posts": .json(#"[{"id":42}]"#),
                "HEAD /mf/42/1.mp3": .status(200),
                "HEAD /mf/42/2.mp3": .status(blockedStatus),
                "HEAD /mf/42/3.mp3": .status(404),
                "HEAD /mf/42/4.mp3": .status(404)
            ])
            defer { session.invalidateAndCancel(); HentaiAsmrFixtureURLProtocol.remove(fixture) }
            let ref = SourceWorkRef(descriptor: provider.descriptor, rawWorkKey: "post:42")

            do {
                _ = try await provider.fetchTracks(ref: ref)
                XCTFail("HTTP \(blockedStatus) 不能成为只含第一轨的成功响应")
            } catch {
                XCTAssertEqual(error as? ExternalSourceError, .blockedByProtection)
            }
            XCTAssertEqual(headPaths(fixture), ["/mf/42/1.mp3", "/mf/42/2.mp3"])

            fixture.setResponse(.status(200), for: "HEAD /mf/42/2.mp3")
            let retried = try await provider.fetchTracks(ref: ref)

            XCTAssertEqual(retried.compactMap { $0.sourceTrackMount?.rawTrackKey },
                           ["post:42/track:1", "post:42/track:2"])
            XCTAssertEqual(headPaths(fixture).filter { $0 == "/mf/42/1.mp3" }.count, 2,
                           "失败后必须重新发现，不能命中缓存的半份列表")
        }
    }

    func testCloudflareChallengeRequestsInAppVerification() async {
        let (provider, fixture, session) = makeProvider(responses: [
            "GET /wp-json/wp/v2/posts": .challenge()
        ])
        defer { session.invalidateAndCancel(); HentaiAsmrFixtureURLProtocol.remove(fixture) }
        let ref = SourceWorkRef(descriptor: provider.descriptor, rawWorkKey: "post:42")

        do {
            _ = try await provider.fetchTracks(ref: ref)
            XCTFail("Cloudflare challenge 应进入站内验证流程")
        } catch {
            XCTAssertEqual(error as? ExternalSourceError,
                           .browserVerificationRequired(sourcePageURL: provider.descriptor.baseURL))
        }
    }

    func testProbeServerErrorsRemainStructuredErrors() async {
        let (provider, fixture, session) = makeProvider(responses: [
            "GET /wp-json/wp/v2/posts": .json(#"[{"id":42}]"#),
            "HEAD /mf/42/1.mp3": .status(500)
        ])
        defer { session.invalidateAndCancel(); HentaiAsmrFixtureURLProtocol.remove(fixture) }
        let ref = SourceWorkRef(descriptor: provider.descriptor, rawWorkKey: "post:42")

        do {
            _ = try await provider.fetchTracks(ref: ref)
            XCTFail("服务端错误不能转成 mediaNotFound")
        } catch {
            XCTAssertEqual(error as? ExternalSourceError,
                           .remoteApplicationError(code: 500, message: ""))
        }
        XCTAssertEqual(headPaths(fixture), ["/mf/42/1.mp3"])
    }

    func testProbeUnexpectedSuccessStatusIsInvalidResponse() async {
        let (provider, fixture, session) = makeProvider(responses: [
            "GET /wp-json/wp/v2/posts": .json(#"[{"id":42}]"#),
            "HEAD /mf/42/1.mp3": .status(204)
        ])
        defer { session.invalidateAndCancel(); HentaiAsmrFixtureURLProtocol.remove(fixture) }
        let ref = SourceWorkRef(descriptor: provider.descriptor, rawWorkKey: "post:42")

        do {
            _ = try await provider.fetchTracks(ref: ref)
            XCTFail("空成功状态不能证明媒体存在或不存在")
        } catch {
            XCTAssertEqual(error as? ExternalSourceError, .invalidResponse)
        }
    }

    func testMissingTracksReturnMediaNotFound() async {
        let (provider, fixture, session) = makeProvider(responses: [
            "GET /wp-json/wp/v2/posts": .json(#"[{"id":42}]"#),
            "HEAD /mf/42/1.mp3": .status(404),
            "HEAD /mf/42/2.mp3": .status(404)
        ])
        defer { session.invalidateAndCancel(); HentaiAsmrFixtureURLProtocol.remove(fixture) }
        let ref = SourceWorkRef(descriptor: provider.descriptor, rawWorkKey: "post:42")

        do {
            _ = try await provider.fetchTracks(ref: ref)
            XCTFail("真实缺失也必须显式报错")
        } catch {
            XCTAssertEqual(error as? ExternalSourceError, .mediaNotFound)
        }
        XCTAssertEqual(headPaths(fixture), ["/mf/42/1.mp3", "/mf/42/2.mp3"])
    }

    private func makeProvider(responses: [String: HentaiAsmrFixture.Response])
        -> (HentaiAsmrSourceProvider, HentaiAsmrFixture, URLSession) {
        let fixture = HentaiAsmrFixture(responses: responses)
        HentaiAsmrFixtureURLProtocol.register(fixture)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HentaiAsmrFixtureURLProtocol.self]
        configuration.httpAdditionalHeaders = ["X-HentaiAsmr-Test": fixture.identifier]
        let session = URLSession(configuration: configuration)
        return (HentaiAsmrSourceProvider(session: session), fixture, session)
    }

    private func query(_ request: URLRequest) -> [String: String] {
        let items = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems } ?? []
        return Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
    }

    private func headPaths(_ fixture: HentaiAsmrFixture) -> [String] {
        fixture.requests.filter { $0.httpMethod == "HEAD" }.compactMap { $0.url?.path }
    }

    private static let postJSON = """
    {"id":42,"slug":"rj01728828","date":"2026-10-08T10:00:00",
     "title":{"rendered":"Newest &amp; calm"},
     "_embedded":{"author":[{"code":"rest_user_invalid_id"}],"wp:term":[
       [{"taxonomy":"category","name":"ASMR"}],
       [{"taxonomy":"post_tag","name":"日常"},{"taxonomy":"post_tag","name":"ASMR"}]
     ]}}
    """

    private static let listJSON = """
    [
      \(postJSON),
      {"id":41,"slug":"rj01728827","date":"2026-10-07T10:00:00",
       "title":{"rendered":"Older work"}}
    ]
    """
}

/// 每个会话通过独立 header 找到固定响应，未配置的请求直接失败，绝不访问外网。
private final class HentaiAsmrFixture: @unchecked Sendable {
    struct Response {
        let statusCode: Int
        let headers: [String: String]
        let body: Data

        static func json(_ text: String, total: Int? = nil) -> Response {
            var headers = ["Content-Type": "application/json"]
            if let total { headers["X-WP-Total"] = String(total) }
            return Response(statusCode: 200, headers: headers, body: Data(text.utf8))
        }

        static func status(_ code: Int) -> Response {
            Response(statusCode: code, headers: ["Content-Type": "text/html"], body: Data())
        }

        static func challenge() -> Response {
            Response(statusCode: 403,
                     headers: ["Content-Type": "text/html", "Cf-Mitigated": "challenge"],
                     body: Data("<title>Just a moment...</title>".utf8))
        }
    }

    let identifier = UUID().uuidString
    private let lock = NSLock()
    private var responses: [String: Response]
    private var recorded: [URLRequest] = []

    init(responses: [String: Response]) {
        self.responses = responses
    }

    var requests: [URLRequest] {
        lock.lock(); defer { lock.unlock() }
        return recorded
    }

    func setResponse(_ response: Response, for key: String) {
        lock.lock(); defer { lock.unlock() }
        responses[key] = response
    }

    func response(for request: URLRequest) -> Response? {
        lock.lock(); defer { lock.unlock() }
        recorded.append(request)
        return responses["\(request.httpMethod ?? "GET") \(request.url?.path ?? "")"]
    }
}

private final class HentaiAsmrFixtureURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var fixtures: [String: HentaiAsmrFixture] = [:]

    static func register(_ fixture: HentaiAsmrFixture) {
        lock.lock(); defer { lock.unlock() }
        fixtures[fixture.identifier] = fixture
    }

    static func remove(_ fixture: HentaiAsmrFixture) {
        lock.lock(); defer { lock.unlock() }
        fixtures.removeValue(forKey: fixture.identifier)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let fixture = request.value(forHTTPHeaderField: "X-HentaiAsmr-Test").flatMap { Self.fixtures[$0] }
        Self.lock.unlock()
        guard let configured = fixture?.response(for: request), let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: configured.statusCode,
                                             httpVersion: nil, headerFields: configured.headers) else {
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: configured.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
