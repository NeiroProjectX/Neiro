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

    func testKeywordSearchFetchesSearchHTMLAndParsesArticleMetadata() async throws {
        let searchHTML = """
        <html><body class="search search-results wp-theme-retrotube">
        <article data-video-uid="1" data-post-id="166928" class="loop-video post-166928 hentry category-asmr">
          <a href="https://hentaiasmr.moe/rj01766491-calm-work.html" title="RJ01766491 – Calm &amp; quiet">
            <div class="post-thumbnail"><div class="post-thumbnail-container">
              <img src="placeholder.jpg" data-src="https://hentaiasmr.moe/wp-content/uploads/2026/11/RJ01766491.jpg">
            </div><span class="duration"><i class="fa fa-clock-o"></i>01:49:45</span></div>
            <header class="entry-header"><span>RJ01766491 – Calm &amp; quiet</span></header>
            <span class="rjcodes">RJ01766491</span>
          </a>
        </article>
        <article data-video-uid="2" data-post-id="166929" class="loop-video post-166929 tag-video">
          <a href="https://hentaiasmr.moe/video-post.html" title="Tagged Video">
            <header class="entry-header"><span>Tagged Video</span></header>
          </a>
        </article>
        <div class="pagination"><ul>
          <li><a class="current">1</a></li>
          <li><a href="https://hentaiasmr.moe/page/12?s=calm%20%26%20quiet">最後</a></li>
        </ul></div>
        </body></html>
        """
        let (provider, fixture, session) = makeProvider(responses: [
            "GET /?s=calm & quiet": .html(searchHTML)
        ])
        defer { session.invalidateAndCancel(); HentaiAsmrFixtureURLProtocol.remove(fixture) }

        let page = try await provider.search(keyword: "  calm & quiet  ", page: 1, pageSize: 20)

        XCTAssertEqual(page.items.count, 1)
        let work = try XCTUnwrap(page.items.first)
        XCTAssertEqual(work.sourceMount?.rawWorkKey, "post:166928")
        XCTAssertEqual(work.title, "Calm & quiet")
        XCTAssertEqual(work.sourceMount?.catalogRJ, "RJ01766491")
        XCTAssertEqual(work.externalMetadata?.totalDurationSeconds, 6585)
        XCTAssertEqual(page.totalPages, 12)
        XCTAssertEqual(fixture.requests.count, 1)
        let request = try XCTUnwrap(fixture.requests.first)
        XCTAssertEqual(request.url?.path, "/")
        XCTAssertEqual(query(request)["s"], "calm & quiet")
    }

    func testRJSearchAndTagArchiveUseHTMLRoutesWithSearchFallback() async throws {
        let tagHTML = """
        <html><body class="archive tag wp-theme-retrotube">
        <article data-post-id="144676" class="loop-video post-144676 hentry tag-healing-">
          <a href="https://hentaiasmr.moe/rj353248.html" title="Healing Work">
            <div class="post-thumbnail"><div class="post-thumbnail-container">
              <img data-src="https://hentaiasmr.moe/wp-content/uploads/2026/05/rj353248_img_main.jpg">
            </div><span class="duration"><i class="fa fa-clock-o"></i>23:15</span></div>
            <header class="entry-header"><span>Healing Work</span></header>
            <span class="rjcodes">RJ353248</span>
          </a>
        </article>
        <div class="pagination"><ul><li><a href="https://hentaiasmr.moe/tag/asmr/page/4">最後</a></li></ul></div>
        </body></html>
        """
        let rjSearchHTML = """
        <html><body class="search search-results wp-theme-retrotube">
        <article data-post-id="42" class="loop-video post-42">
          <a href="https://hentaiasmr.moe/rj01728828.html" title="RJ01728828 – Exact RJ">
            <header class="entry-header"><span>RJ01728828 – Exact RJ</span></header>
            <span class="rjcodes">RJ01728828</span>
          </a>
        </article>
        </body></html>
        """
        let (provider, fixture, session) = makeProvider(responses: [
            "GET /?s=RJ01728828": .html(rjSearchHTML),
            "GET /tag/asmr": .html(tagHTML),
            "GET /tag/治愈": .status(404),
            "GET /?s=治愈": .html(rjSearchHTML)
        ])
        defer { session.invalidateAndCancel(); HentaiAsmrFixtureURLProtocol.remove(fixture) }

        let rjPage = try await provider.search(keyword: " rj01728828\n", page: 1, pageSize: 20)
        XCTAssertEqual(rjPage.items.first?.sourceMount?.catalogRJ, "RJ01728828")

        let tagPage = try await provider.list(ExternalSourceListRequest(
            keyword: "ASMR", tagQuery: "ASMR", page: 1, pageSize: 20
        ))
        XCTAssertEqual(tagPage.items.first?.sourceMount?.catalogRJ, "RJ353248")
        XCTAssertEqual(tagPage.items.first?.externalMetadata?.totalDurationSeconds, 1395)
        XCTAssertEqual(tagPage.totalPages, 4)

        let fallbackPage = try await provider.list(ExternalSourceListRequest(
            keyword: "治愈", tagQuery: "治愈", page: 1, pageSize: 20
        ))
        XCTAssertEqual(fallbackPage.items.first?.sourceMount?.rawWorkKey, "post:42")
    }

    func testExactRJSearchPrefersSlugAPIAndFiltersFuzzyHTMLFallback() async throws {
        let slugJSON = #"[{"id":777,"slug":"rj01562884","date":"2026-10-08T10:00:00","title":{"rendered":"Exact Target"}}]"#
        let (slugProvider, slugFixture, slugSession) = makeProvider(responses: [
            "GET /wp-json/wp/v2/posts?slug=rj01562884": .json(slugJSON, total: 1)
        ])
        defer { slugSession.invalidateAndCancel(); HentaiAsmrFixtureURLProtocol.remove(slugFixture) }

        let exactSlugPage = try await slugProvider.search(keyword: " rj01562884 ", page: 1, pageSize: 20)
        XCTAssertEqual(exactSlugPage.items.count, 1)
        XCTAssertEqual(exactSlugPage.items.first?.sourceMount?.catalogRJ, "RJ01562884")
        XCTAssertEqual(exactSlugPage.items.first?.title, "Exact Target")
        XCTAssertEqual(slugFixture.requests.first?.url?.path, "/wp-json/wp/v2/posts")

        let fuzzyHTML = """
        <html><body class="search search-results wp-theme-retrotube">
        <article data-post-id="1" class="loop-video post-1">
          <a href="https://hentaiasmr.moe/rj01582844.html" title="RJ01582844 – Wrong 1">
            <header class="entry-header"><span>RJ01582844 – Wrong 1</span></header>
            <span class="rjcodes">RJ01582844</span>
          </a>
        </article>
        <article data-post-id="2" class="loop-video post-2">
          <a href="https://hentaiasmr.moe/rj01562884.html" title="RJ01562884 – Exact Match">
            <header class="entry-header"><span>RJ01562884 – Exact Match</span></header>
            <span class="rjcodes">RJ01562884</span>
          </a>
        </article>
        <article data-post-id="3" class="loop-video post-3">
          <a href="https://hentaiasmr.moe/rj01562844.html" title="RJ01562844 – Wrong 2">
            <header class="entry-header"><span>RJ01562844 – Wrong 2</span></header>
            <span class="rjcodes">RJ01562844</span>
          </a>
        </article>
        </body></html>
        """
        let (htmlProvider, htmlFixture, htmlSession) = makeProvider(responses: [
            "GET /?s=RJ01562884": .html(fuzzyHTML)
        ])
        defer { htmlSession.invalidateAndCancel(); HentaiAsmrFixtureURLProtocol.remove(htmlFixture) }

        let filteredPage = try await htmlProvider.search(keyword: "rj01562884", page: 1, pageSize: 20)
        XCTAssertEqual(filteredPage.items.count, 1)
        XCTAssertEqual(filteredPage.items.first?.sourceMount?.catalogRJ, "RJ01562884")
        XCTAssertEqual(filteredPage.items.first?.title, "Exact Match")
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
            """),
            "GET /maniax/api/=/product.json": .json("""
            [{"workno":"RJ01728828","work_name":"Cleaned DLsite Title","maker_name":"CircleA",
              "age_category_string":"18禁","regist_date":"2026-10-01 00:00:00",
              "creaters":{"voice_by":[{"name":"CV1"},{"name":"CV2"}]},
              "genres":[{"name":"治愈"},{"name":"掏耳"}]}]
            """)
        ])
        defer { session.invalidateAndCancel(); HentaiAsmrFixtureURLProtocol.remove(fixture) }
        let ref = SourceWorkRef(descriptor: provider.descriptor, rawWorkKey: "post:42")

        let work = try await provider.fetchWork(ref: ref)

        XCTAssertEqual(work.title, "Cleaned DLsite Title")
        XCTAssertEqual(work.circleName, "CircleA")
        XCTAssertEqual(work.externalMetadata?.circleName, "CircleA")
        XCTAssertEqual(work.externalMetadata?.voiceActors, ["CV1", "CV2"])
        XCTAssertEqual(work.externalMetadata?.ageRating, "18禁")
        XCTAssertEqual(work.externalMetadata?.genres, ["治愈", "掏耳"])
        XCTAssertEqual(work.externalMetadata?.publishedDate, "2026-10-08T10:00:00")
        XCTAssertEqual(work.externalMetadata?.releaseDate, "2026-10-01 00:00:00")
        XCTAssertEqual(work.externalMetadata?.price, 500)
        XCTAssertEqual(work.externalMetadata?.strikethroughPrice, 1000)
        XCTAssertEqual(work.externalMetadata?.rating, 4.25)
        XCTAssertTrue(fixture.requests.contains {
            $0.url?.host == "www.dlsite.com"
                && $0.url?.path == "/maniax/product/info/ajax"
                && query($0)["product_id"] == "RJ01728828"
        })
        XCTAssertTrue(fixture.requests.contains {
            $0.url?.host == "www.dlsite.com"
                && $0.url?.path == "/maniax/api/=/product.json"
                && query($0)["workno"] == "RJ01728828"
        })
    }

    func testFailedDetailEnrichmentKeepsListMetadata() async throws {
        let (provider, fixture, session) = makeProvider(responses: [
            "GET /wp-json/wp/v2/posts": .json("[\(Self.postJSON)]", total: 1),
            "GET /maniax/product/info/ajax": .status(503),
            "GET /maniax/api/=/product.json": .status(503)
        ])
        defer { session.invalidateAndCancel(); HentaiAsmrFixtureURLProtocol.remove(fixture) }
        let ref = SourceWorkRef(descriptor: provider.descriptor, rawWorkKey: "post:42")

        let work = try await provider.fetchWork(ref: ref)

        XCTAssertEqual(work.externalMetadata?.genres, ["ASMR", "日常"])
        XCTAssertEqual(work.externalMetadata?.publishedDate, "2026-10-08T10:00:00")
        XCTAssertNil(work.externalMetadata?.price)
        XCTAssertNil(work.externalMetadata?.releaseDate)
    }

    func testListFiltersVideoPostsAndStripsRJTitlePrefix() async throws {
        let mixedJSON = """
        [
          {"id":100,"slug":"video-1","date":"2026-12-01T10:00:00","title":{"rendered":"[Video] Demo"}},
          {"id":101,"slug":"vodeo-2","date":"2026-12-01T10:00:00","title":{"rendered":"[Vodeo] Typo"}},
          {"id":102,"slug":"tagged-video","date":"2026-12-01T10:00:00","title":{"rendered":"Real Video"},
           "_embedded":{"wp:term":[[{"taxonomy":"post_tag","name":"Video"}]]}},
          {"id":103,"slug":"rj01777069","date":"2026-12-01T10:00:00",
           "title":{"rendered":"RJ01777069 – Clean Audio Work"}}
        ]
        """
        let (provider, fixture, session) = makeProvider(responses: [
            "GET /wp-json/wp/v2/tags": .json("[]"),
            "GET /wp-json/wp/v2/categories": .json("[]"),
            "GET /wp-json/wp/v2/posts": .json(mixedJSON, total: 4)
        ])
        defer { session.invalidateAndCancel(); HentaiAsmrFixtureURLProtocol.remove(fixture) }

        let page = try await provider.list(ExternalSourceListRequest(page: 1, pageSize: 20))

        XCTAssertEqual(page.items.compactMap { $0.sourceMount?.rawWorkKey }, ["post:103"])
        XCTAssertEqual(page.items.first?.title, "Clean Audio Work")
    }

    func testSixDigitBracketedRJExtractsCatalogIDAndDLsiteCoverAndStripsPrefix() async throws {
        let sixDigitJSON = """
        [
          {"id":208,"slug":"a-day-on-human-farm","date":"2021-06-25T10:00:00",
           "title":{"rendered":"[RJ168039] A Day On Human Farm"},
           "_embedded":{"wp:term":[[{"taxonomy":"post_tag","name":"RJ168039"}]]}}
        ]
        """
        let (provider, fixture, session) = makeProvider(responses: [
            "GET /wp-json/wp/v2/tags": .json("[]"),
            "GET /wp-json/wp/v2/categories": .json("[]"),
            "GET /wp-json/wp/v2/posts": .json(sixDigitJSON, total: 1)
        ])
        defer { session.invalidateAndCancel(); HentaiAsmrFixtureURLProtocol.remove(fixture) }

        let page = try await provider.list(ExternalSourceListRequest(page: 1, pageSize: 20))
        let item = try XCTUnwrap(page.items.first)
        XCTAssertEqual(item.title, "A Day On Human Farm")
        XCTAssertEqual(item.sourceId, "RJ168039")
        XCTAssertEqual(item.sourceMount?.catalogRJ, "RJ168039")
        XCTAssertEqual(item.sourceMount?.coverURL?.absoluteString,
                       "https://img.dlsite.jp/modpub/images2/work/doujin/RJ169000/RJ168039_img_main.jpg")
    }

    func testFilteredHTMLSortPaginationFetchesIncludeOrder() async throws {
        let html = """
        <article id="post-101"></article>
        <article id="post-102"></article>
        <a href="https://hentaiasmr.moe/page/3/?filter=longest">3</a>
        """
        let includeJSON = """
        [
          {"id":102,"slug":"rj01728828","date":"2026-10-08T10:00:00","title":{"rendered":"Second"}},
          {"id":101,"slug":"rj01728827","date":"2026-10-07T10:00:00","title":{"rendered":"First"}}
        ]
        """
        let (provider, fixture, session) = makeProvider(responses: [
            "GET /wp-json/wp/v2/tags": .json("[]"),
            "GET /wp-json/wp/v2/categories": .json("[]"),
            "GET /": .html(html),
            "GET /page/3": .html(html),
            "GET /wp-json/wp/v2/posts": .json(includeJSON, total: 2)
        ])
        defer { session.invalidateAndCancel(); HentaiAsmrFixtureURLProtocol.remove(fixture) }

        let page = try await provider.list(ExternalSourceListRequest(
            sortOrder: .longest, sortDirection: .asc, page: 1, pageSize: 20
        ))

        XCTAssertEqual(page.items.count, 2)
        let postsReq = try XCTUnwrap(fixture.requests.last { $0.url?.path == "/wp-json/wp/v2/posts" })
        XCTAssertEqual(query(postsReq)["orderby"], "include")
        XCTAssertEqual(query(postsReq)["include"], "102,101")
    }

    func testMP3HeaderDurationParserEstimatesXingDuration() {
        // ID3v2 header (0 bytes payload -> total 10 bytes) + MPEG1 Layer3 128kbps 44100Hz Xing header (1000 frames).
        var data = Data([0x49, 0x44, 0x33, 0x03, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
        var frame = [UInt8](repeating: 0, count: 64)
        // MPEG1 (11) Layer3 (01) no-CRC (1) -> 0xFF, 0xFB; 128kbps (9) 44100Hz (0) pad=0 -> 0x90; mono (11) -> 0xC0
        frame[0] = 0xFF
        frame[1] = 0xFB
        frame[2] = 0x90
        frame[3] = 0xC0
        // Mono side info = 17 bytes -> Xing at offset 4 + 17 = 21
        frame[21] = 0x58 // 'X'
        frame[22] = 0x69 // 'i'
        frame[23] = 0x6E // 'n'
        frame[24] = 0x67 // 'g'
        frame[28] = 0x01 // flags: frames present
        // frames = 1000
        frame[29] = 0x00
        frame[30] = 0x00
        frame[31] = 0x03
        frame[32] = 0xE8
        data.append(contentsOf: frame)

        let duration = MP3HeaderDurationParser.estimateDuration(from: data, sliceOffset: 0, totalFileBytes: 418_000)
        // 1000 * 1152 / 44100 ≈ 26.122s
        XCTAssertNotNil(duration)
        XCTAssertEqual(duration ?? 0, 1000.0 * 1152.0 / 44100.0, accuracy: 0.05)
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

    func testEnrichTracksSendsRefererAndFallsBackToContentRangeForSizeAndDuration() async throws {
        // 构造带 MPEG1-L3 CBR 帧与总字节声明的 Range 响应，模拟 HEAD 返回 405 时仅靠 Range GET 恢复体积和时长。
        var mp3Slice = Data([0xFF, 0xFB, 0x90, 0x00]) // 44.1kHz, 128 kbps -> frame = 417 bytes
        mp3Slice.append(Data(repeating: 0, count: 413))
        mp3Slice.append(contentsOf: [0xFF, 0xFB, 0x90, 0x00])
        mp3Slice.append(Data(repeating: 0, count: 413))
        let totalBytes = 1_600_000 // ~100s at 128kbps
        let rangeResponse = HentaiAsmrFixture.Response(
            statusCode: 206,
            headers: [
                "Content-Type": "audio/mpeg",
                "Content-Range": "bytes 0-\(mp3Slice.count - 1)/\(totalBytes)"
            ],
            body: mp3Slice
        )
        let (provider, fixture, session) = makeProvider(responses: [
            "HEAD /mf/42/1.mp3": .status(405),
            "GET /mf/42/1.mp3": rangeResponse
        ])
        defer { session.invalidateAndCancel(); HentaiAsmrFixtureURLProtocol.remove(fixture) }
        let ref = SourceWorkRef(descriptor: provider.descriptor, rawWorkKey: "post:42")
        let node = try TrackNode(
            type: .audio,
            title: "Track 1.mp3",
            hash: "post:42/track:1",
            mediaStreamUrl: "https://hentaiasmr.moe/mf/42/1.mp3",
            sourceTrackMount: SourceTrackMount(rawTrackKey: "post:42/track:1")
        )
        let enriched = await provider.enrichTracks([node], ref: ref)
        XCTAssertEqual(enriched.count, 1)
        XCTAssertEqual(enriched[0].size, totalBytes)
        XCTAssertEqual(try XCTUnwrap(enriched[0].duration), 100.0, accuracy: 0.5)
        let getRequests = fixture.requests.filter { $0.httpMethod == "GET" && $0.url?.path == "/mf/42/1.mp3" }
        XCTAssertEqual(getRequests.first?.value(forHTTPHeaderField: "Referer"), "https://hentaiasmr.moe/")
    }

    func testSearchEnrichmentPreservesDurationAndHandlesRichCooldown() async throws {
        let searchHTML = """
        <html><body class="search search-results wp-theme-retrotube">
        <article data-post-id="99" class="loop-video post-99">
          <a href="https://hentaiasmr.moe/rj168039-fallback.html" title="[RJ168039] Fallback Work">
            <div class="post-thumbnail"><div class="post-thumbnail-container">
              <img data-src="https://hentaiasmr.moe/wp-content/uploads/2026/05/rj168039.jpg">
            </div><span class="duration"><i class="fa fa-clock-o"></i>45:10</span></div>
            <header class="entry-header"><span>[RJ168039] Fallback Work</span></header>
            <span class="rjcodes">RJ168039</span>
          </a>
        </article>
        </body></html>
        """
        let (provider, fixture, session) = makeProvider(responses: [
            "GET /?s=RJ168039": .html(searchHTML),
            "GET /maniax/product/info/ajax": .json("""
            {"RJ168039":{"work_name":"公式标题Fallback","price":660}}
            """),
            "GET /maniax/api/=/product.json": HentaiAsmrFixture.Response(
                statusCode: 429,
                headers: ["Content-Type": "text/plain", "Retry-After": "30"],
                body: Data()
            )
        ])
        defer { session.invalidateAndCancel(); HentaiAsmrFixtureURLProtocol.remove(fixture) }

        let page = try await provider.search(keyword: "RJ168039", page: 1, pageSize: 20)
        XCTAssertEqual(page.items.count, 1)
        XCTAssertEqual(page.items.first?.sourceMount?.catalogRJ, "RJ168039")

        let enriched = await provider.enrichWorks(page.items)
        let work = try XCTUnwrap(enriched.first)
        XCTAssertEqual(work.title, "公式标题Fallback")
        XCTAssertEqual(work.externalMetadata?.price, 660)
        XCTAssertEqual(work.externalMetadata?.totalDurationSeconds, 2710)
        XCTAssertEqual(work.externalMetadata?.hasCatalogEnrichment, false,
                       "richProduct 触发 429 冷却时应允许冷却结束后继续补齐官方标签")
    }

    func testBatchMetricsPrefetchPopulatesAllMetricsInSingleRequestWithoutMarkingRichComplete() async throws {
        let postsJSON = """
        [
          {"id":101,"slug":"rj245055","date":"2026-10-08T10:00:00","title":{"rendered":"RJ245055 作品A"}},
          {"id":102,"slug":"rj245056","date":"2026-10-07T10:00:00","title":{"rendered":"RJ245056 作品B"}}
        ]
        """
        let (provider, fixture, session) = makeProvider(responses: [
            "GET /wp-json/wp/v2/posts": .json(postsJSON, total: 2),
            "GET /maniax/product/info/ajax": .json("""
            {
              "RJ245055":{"work_name":"作品A","price":880,"dl_count":500,"rate_average_2dp":4.8,"rate_count":30,"review_count":4},
              "RJ245056":{"work_name":"作品B","price":1100,"dl_count":220,"rate_average_2dp":4.5,"rate_count":12,"review_count":2}
            }
            """)
        ])
        defer { session.invalidateAndCancel(); HentaiAsmrFixtureURLProtocol.remove(fixture) }

        let page = try await provider.browse(page: 1, pageSize: 20)
        XCTAssertEqual(page.items.count, 2)

        let metricsPrefetched = await provider.enrichCatalogBatchMetrics(page.items)
        XCTAssertEqual(metricsPrefetched.compactMap { $0.externalMetadata?.price }, [880, 1100])
        XCTAssertEqual(metricsPrefetched.compactMap { $0.externalMetadata?.salesCount }, [500, 220])
        XCTAssertEqual(metricsPrefetched.compactMap { $0.externalMetadata?.reviewCount }, [4, 2])
        XCTAssertTrue(metricsPrefetched.allSatisfy { $0.externalMetadata?.hasCatalogEnrichment == false },
                      "阶段一仅预取批量数值，不得阻断后续可见卡片补齐标签和声优")
        let ajaxCalls = fixture.requests.filter { $0.url?.path == "/maniax/product/info/ajax" }.count
        XCTAssertEqual(ajaxCalls, 1)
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

    func testParsesEmbeddedID3v2CHAPChapters() {
        func uint32BE(_ value: UInt32) -> [UInt8] {
            [
                UInt8((value >> 24) & 0xFF),
                UInt8((value >> 16) & 0xFF),
                UInt8((value >> 8) & 0xFF),
                UInt8(value & 0xFF)
            ]
        }
        func syncsafe(_ value: Int) -> [UInt8] {
            [
                UInt8((value >> 21) & 0x7F),
                UInt8((value >> 14) & 0x7F),
                UInt8((value >> 7) & 0x7F),
                UInt8(value & 0x7F)
            ]
        }
        func makeCHAPFrame(id: String, startMs: UInt32, endMs: UInt32, title: String) -> [UInt8] {
            var tit2Payload: [UInt8] = [0x03] // UTF-8
            tit2Payload.append(contentsOf: title.utf8)
            var tit2Frame = Array("TIT2".utf8)
            tit2Frame.append(contentsOf: uint32BE(UInt32(tit2Payload.count)))
            tit2Frame.append(contentsOf: [0x00, 0x00])
            tit2Frame.append(contentsOf: tit2Payload)

            var chapPayload = Array(id.utf8) + [0x00]
            chapPayload.append(contentsOf: uint32BE(startMs))
            chapPayload.append(contentsOf: uint32BE(endMs))
            chapPayload.append(contentsOf: uint32BE(0xFFFF_FFFF))
            chapPayload.append(contentsOf: uint32BE(0xFFFF_FFFF))
            chapPayload.append(contentsOf: tit2Frame)

            var frame = Array("CHAP".utf8)
            frame.append(contentsOf: uint32BE(UInt32(chapPayload.count)))
            frame.append(contentsOf: [0x00, 0x00])
            frame.append(contentsOf: chapPayload)
            return frame
        }

        let body = makeCHAPFrame(id: "ch1", startMs: 0, endMs: 420_000, title: "序章")
            + makeCHAPFrame(id: "ch2", startMs: 420_000, endMs: 1_200_000, title: "耳语本篇")
        var tag: [UInt8] = Array("ID3".utf8) + [0x03, 0x00, 0x00] + syncsafe(body.count)
        tag.append(contentsOf: body)

        let chapters = MP3HeaderDurationParser.parseID3Chapters(from: Data(tag))
        XCTAssertEqual(chapters.count, 2)
        XCTAssertEqual(chapters[0].title, "序章")
        XCTAssertEqual(chapters[0].startTime, 0, accuracy: 0.001)
        XCTAssertEqual(chapters[1].title, "耳语本篇")
        XCTAssertEqual(chapters[1].startTime, 420, accuracy: 0.001)
    }

    func testSingleTrackChapterAlignerMatchesDurationAndRejectsMismatch() throws {
        let mp3Folder = try TrackNode(type: .folder, title: "MP3", hash: "f1", children: [
            try TrackNode(type: .audio, title: "01_开场.mp3", hash: "a1", duration: 600),
            try TrackNode(type: .audio, title: "02_正篇.mp3", hash: "a2", duration: 1205)
        ])
        let aligned = SingleTrackChapterAligner.align(
            singleTrackKey: "post:42/track:1",
            singleTrackDuration: 1800,
            catalogTracks: [mp3Folder]
        )
        XCTAssertEqual(aligned.count, 2)
        XCTAssertEqual(aligned[0].title, "01_开场")
        XCTAssertEqual(aligned[0].startTime, 0, accuracy: 0.001)
        XCTAssertEqual(aligned[1].title, "02_正篇")
        XCTAssertEqual(aligned[1].startTime, 600, accuracy: 0.001)
        XCTAssertEqual(aligned[1].rawTrackKey, "post:42/track:1")

        // 总时长偏差超过容差时放弃生成假章节
        let mismatched = SingleTrackChapterAligner.align(
            singleTrackKey: "post:42/track:1",
            singleTrackDuration: 3600,
            catalogTracks: [mp3Folder]
        )
        XCTAssertTrue(mismatched.isEmpty)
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

/// 每个会话通过独立 header 找到固定响应，未配置的请求直接失败，隔离外部网络。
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

        static func html(_ text: String) -> Response {
            Response(statusCode: 200, headers: ["Content-Type": "text/html"], body: Data(text.utf8))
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
        let baseKey = "\(request.httpMethod ?? "GET") \(request.url?.path ?? "")"
        if let queryItems = request.url.flatMap({ URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems }) {
            for item in queryItems {
                let exactKey = "\(baseKey)?\(item.name)=\(item.value ?? "")"
                if let exact = responses[exactKey] {
                    return exact
                }
            }
        }
        return responses[baseKey]
    }
}

private final class HentaiAsmrFixtureURLProtocol: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var fixtures: [String: HentaiAsmrFixture] = [:]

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
