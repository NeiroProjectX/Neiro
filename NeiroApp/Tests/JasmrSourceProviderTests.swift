import Foundation
import XCTest
@testable import Neiro

@MainActor
final class JasmrSourceProviderTests: XCTestCase {
    func testBrowseDefaultsToChineseTitleFiltersEarlyAccessAndPreservesTrilingualVariants() async throws {
        let (provider, fixture, session) = makeProvider(responses: [
            "/api/v1/search": .json(Self.searchJSON)
        ])
        defer { session.invalidateAndCancel(); JasmrFixtureProtocol.remove(fixture) }

        let page = try await provider.browse(page: 1, pageSize: 20)
        XCTAssertEqual(page.totalCount, 2)
        XCTAssertEqual(page.items.count, 1, "抢先看未解锁作品应被过滤，仅保留可公开播放条目")
        let work = try XCTUnwrap(page.items.first)
        XCTAssertEqual(work.title, "百合密闭空间")
        XCTAssertEqual(work.sourceMount?.catalogRJ, "RJ01265685")
        XCTAssertEqual(work.externalMetadata?.genres, ["治愈"])
        XCTAssertEqual(work.externalMetadata?.voiceActors, ["声优中"])
        XCTAssertEqual(work.externalMetadata?.localizedVariants[.japanese]?.title, "百合ロッカー")
        XCTAssertEqual(work.externalMetadata?.localizedVariants[.english]?.title, "Yuri Locker")
        XCTAssertEqual(work.externalMetadata?.localizedVariants[.japanese]?.genres, ["癒し"])

        let switchedJP = try XCTUnwrap(work.externalMetadata?.resolvedVariant(for: .japanese))
            .let { work.applyingExternalVariant($0) }
        XCTAssertEqual(switchedJP.title, "百合ロッカー")
        XCTAssertEqual(switchedJP.externalMetadata?.genres, ["癒し"])
    }

    func testListBuildsFilterAndSortQueryParameters() async throws {
        let (provider, fixture, session) = makeProvider(responses: [
            "/api/v1/search": .json(Self.searchJSON)
        ])
        defer { session.invalidateAndCancel(); JasmrFixtureProtocol.remove(fixture) }

        var filters = ExternalJasmrFilterOptions()
        filters.uploadDate = .month
        filters.minDurationMinutes = 30
        filters.maxDurationMinutes = 180
        filters.includeAllAges = false
        filters.includeR15 = true
        filters.includeR18 = true
        filters.searchTracks = true

        _ = try await provider.list(ExternalSourceListRequest(
            keyword: "ear",
            sortOrder: .topRated,
            jasmrFilters: filters,
            page: 2,
            pageSize: 20
        ))

        let url = try XCTUnwrap(fixture.sourceRequests.last?.url)
        let query = Dictionary(
            uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [])
                .compactMap { item in item.value.map { (item.name, $0) } }
        )
        XCTAssertEqual(query["page"], "1")
        XCTAssertEqual(query["limit"], "20")
        XCTAssertEqual(query["all"], "false")
        XCTAssertEqual(query["r15"], "true")
        XCTAssertEqual(query["r18"], "true")
        XCTAssertEqual(query["date"], "month")
        XCTAssertEqual(query["min"], "30")
        XCTAssertEqual(query["max"], "180")
        XCTAssertEqual(query["tracks"], "true")
        XCTAssertEqual(query["sort"], "likesDescending")
        XCTAssertEqual(query["search"], "ear")
    }

    func testVideoContainerEntryResolvesAsAudioOnlyProgressiveStreamAndRejectsEarlyAccess() async throws {
        let (provider, fixture, session) = makeProvider(responses: [
            "/api/v1/videos:RJ300204": .json(Self.videoDetailJSON),
            "/api/v1/videos:RJ999999": .json(Self.earlyAccessDetailJSON)
        ])
        defer { session.invalidateAndCancel(); JasmrFixtureProtocol.remove(fixture) }

        let ref = SourceWorkRef(descriptor: provider.descriptor, rawWorkKey: "RJ300204")
        let work = try await provider.fetchWork(ref: ref)
        let nodes = try await provider.fetchTracks(ref: ref)
        XCTAssertEqual(work.title, "老作品中文标题")
        XCTAssertEqual(work.duration, 9_685)
        let zhChapters = try XCTUnwrap(work.externalMetadata?.audioChapters)
        XCTAssertEqual(zhChapters.map(\.title), ["序章", "第二轨"])
        XCTAssertEqual(zhChapters.map(\.startTime), [0, 488])
        let jpChapters = try XCTUnwrap(work.externalMetadata?.localizedVariants[.japanese]?.audioChapters)
        XCTAssertEqual(jpChapters.map(\.title), ["プロローグ", "トラック2"])

        let node = try XCTUnwrap(nodes.first)
        XCTAssertEqual(node.type, .audio)
        XCTAssertEqual(node.formatHint, "mp4")
        let trackRef = SourceTrackRef(work: ref, rawTrackKey: try XCTUnwrap(node.sourceTrackMount?.rawTrackKey))
        let resolved = try await provider.resolveMedia(track: trackRef)
        XCTAssertEqual(resolved.url.absoluteString, "https://www.jasmr.net/media/video/RJ300204.mp4")
        XCTAssertEqual(resolved.kind, .progressiveAudio)
        XCTAssertFalse(resolved.supportsAudioEffects)
        XCTAssertEqual(resolved.headers["Referer"], "https://www.jasmr.net/zh/")

        let lockedRef = SourceWorkRef(descriptor: provider.descriptor, rawWorkKey: "RJ999999")
        do {
            _ = try await provider.fetchWork(ref: lockedRef)
            XCTFail("未解锁的抢先看作品应返回 membership 权限受限")
        } catch let error as ExternalSourceError {
            guard case .accessRestricted(let requirement, _) = error else {
                return XCTFail("预期 accessRestricted，实际为: \(error)")
            }
            XCTAssertEqual(requirement, .membership)
        }
    }

    func testHybridEnrichmentPreservesChineseTitleAndFillsDLsiteMetricsAndEmptyTags() async throws {
        let (provider, fixture, session) = makeProvider(responses: [
            "/api/v1/search": .json(Self.emptyTagsSearchJSON),
            "/maniax/product/info/ajax": .json(#"{"RJ01584624":{"work_name":"日文公式名","price":1320,"rate_average_2dp":4.85,"rate_count":99,"dl_count":420,"regist_date":"2026-10-01"}}"#),
            "/maniax/api/=/product.json": .json(#"[{"workno":"RJ01584624","work_name":"日文公式名","maker_name":"公式社团","genres":[{"name":"耳かき"}],"creaters":{"voice_by":[{"name":"公式CV"}]},"age_category_string":"18禁"}]"#)
        ])
        defer { session.invalidateAndCancel(); JasmrFixtureProtocol.remove(fixture) }

        let page = try await provider.browse(page: 1, pageSize: 20)
        let enriched = await provider.enrichWorks(page.items)
        let work = try XCTUnwrap(enriched.first)
        XCTAssertEqual(work.title, "首选中文标题", "DLsite 丰富不得覆盖 JASMR 默认中文标题")
        XCTAssertEqual(work.circleName, "公式社团")
        XCTAssertEqual(work.externalMetadata?.price, 1320)
        XCTAssertEqual(work.externalMetadata?.rating, 4.85)
        XCTAssertEqual(work.externalMetadata?.salesCount, 420)
        XCTAssertEqual(work.externalMetadata?.genres, ["耳かき"], "原站标签为空时应由 DLsite 标签兜底补齐")
    }

    func testParserRejectsProtocolRelativeHTTPAndExtremeDurationOverflow() throws {
        let json = #"""
        {
          "id": 4040,
          "rjCode": "RJ404040",
          "thumbnail": "//evil.example/cover.png",
          "source": "http://insecure.example/audio.mp3",
          "duration": "99999999999999999:00:00",
          "title": {"chinese": "安全边界测试"}
        }
        """#
        let parsed = try JasmrPageParser.parseDetail(data: Data(json.utf8))
        XCTAssertNil(parsed.siteCoverURL)
        XCTAssertNil(parsed.mediaURL)
        XCTAssertNil(parsed.durationSeconds)
    }

    // MARK: - Test Helpers & Fixtures

    private func makeProvider(responses: [String: JasmrFixture.Response]) -> (JasmrSourceProvider, JasmrFixture, URLSession) {
        let fixture = JasmrFixture(responses: responses)
        JasmrFixtureProtocol.register(fixture)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [JasmrFixtureProtocol.self]
        config.httpAdditionalHeaders = ["X-Jasmr-Test": fixture.identifier]
        let session = URLSession(configuration: config)
        let provider = JasmrSourceProvider(session: session, catalogSession: session)
        return (provider, fixture, session)
    }

    private static let searchJSON = #"""
    {
      "totalCount": 2,
      "results": [
        {
          "id": 2624,
          "rjCode": "RJ01265685",
          "ageRating": "r18",
          "duration": "1:05:10",
          "thumbnail": "/media/images/RJ01265685/cover.webp",
          "title": {"chinese": "百合密闭空间", "japanese": "百合ロッカー", "english": "Yuri Locker"},
          "circle": "{\"id\": 3, \"kana\": \"スタジオ\", \"romaji\": \"studio\"}",
          "tags": [
            {"type": "tag", "chinese": "治愈", "japanese": "癒し", "english": "Healing"},
            {"type": "va", "chinese": "声优中", "japanese": "声優日", "english": "VA EN"}
          ]
        },
        {
          "id": 9999,
          "rjCode": "RJ999999",
          "earlyAccessLocked": true,
          "title": {"chinese": "会员抢先看", "japanese": "先行公開", "english": "Early Access"}
        }
      ]
    }
    """#

    private static let emptyTagsSearchJSON = #"""
    {
      "totalCount": 1,
      "results": [
        {
          "id": 3100,
          "rjCode": "RJ01584624",
          "ageRating": "r18",
          "duration": "2:41:17",
          "title": {"chinese": "首选中文标题", "japanese": "日本語原題", "english": "English Title"},
          "circle": {"id": 10, "kana": "站点社团"},
          "tags": []
        }
      ]
    }
    """#

    private static let videoDetailJSON = #"""
    {
      "id": 101,
      "rjCode": "RJ300204",
      "type": "video",
      "source": "/media/video/RJ300204.mp4",
      "duration": "2:41:25",
      "ageRating": "r18",
      "earlyAccessLocked": false,
      "status": "approved",
      "title": {"chinese": "老作品中文标题", "japanese": "旧作タイトル", "english": "Legacy Video Title"},
      "tracks": "[{\"title\":{\"chinese\":\"序章\",\"japanese\":\"プロローグ\",\"english\":\"Prologue\"},\"length\":488},{\"title\":{\"chinese\":\"第二轨\",\"japanese\":\"トラック2\",\"english\":\"Track 2\"},\"length\":120}]"
    }
    """#

    private static let earlyAccessDetailJSON = #"""
    {
      "id": 9999,
      "rjCode": "RJ999999",
      "type": "audio",
      "source": "",
      "earlyAccessLocked": true,
      "status": "approved",
      "title": {"chinese": "会员抢先看"}
    }
    """#
}

private extension ExternalLocalizedVariant {
    func `let`<T>(_ transform: (ExternalLocalizedVariant) -> T) -> T {
        transform(self)
    }
}

private final class JasmrFixture: @unchecked Sendable {
    struct Response {
        let status: Int
        let headers: [String: String]
        let body: Data

        static func json(_ string: String) -> Response {
            Response(status: 200, headers: ["Content-Type": "application/json"], body: Data(string.utf8))
        }
    }

    let identifier = UUID().uuidString
    private let lock = NSLock()
    private let responses: [String: Response]
    private(set) var sourceRequests: [URLRequest] = []

    init(responses: [String: Response]) {
        self.responses = responses
    }

    func response(for request: URLRequest) -> Response? {
        guard let url = request.url else { return nil }
        let path = url.path
        if url.host == "www.jasmr.net" {
            lock.lock(); sourceRequests.append(request); lock.unlock()
            if path == "/api/v1/videos",
               let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
               let code = items.first(where: { $0.name == "code" || $0.name == "id" })?.value,
               let exact = responses["\(path):\(code)"] {
                return exact
            }
        }
        return responses[path]
    }
}

private final class JasmrFixtureProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var fixtures: [String: JasmrFixture] = [:]

    static func register(_ fixture: JasmrFixture) {
        lock.lock(); fixtures[fixture.identifier] = fixture; lock.unlock()
    }

    static func remove(_ fixture: JasmrFixture) {
        lock.lock(); fixtures[fixture.identifier] = nil; lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let fixture = request.value(forHTTPHeaderField: "X-Jasmr-Test").flatMap { Self.fixtures[$0] }
        Self.lock.unlock()
        guard let configured = fixture?.response(for: request), let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: configured.status, httpVersion: nil,
                                             headerFields: configured.headers) else {
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: configured.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
