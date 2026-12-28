import Foundation
import XCTest
@testable import Neiro

@MainActor
final class Asmr18FansSourceProviderTests: XCTestCase {
    func testAllRankingsPreserveTheSourceOrderAcrossPagesAndRefresh() async throws {
        let (provider, fixture, session) = makeProvider()
        defer { session.invalidateAndCancel(); Asmr18FansFixtureURLProtocol.remove(fixture) }
        let slugs = ["rj01000003", "rj01708868", "rj01000002"]
        let second = Self.postJSON.replacingOccurrences(of: "33560", with: "33561")
            .replacingOccurrences(of: "rj01708868", with: "rj01000002")
        let third = Self.postJSON.replacingOccurrences(of: "33560", with: "33562")
            .replacingOccurrences(of: "rj01708868", with: "rj01000003")
        fixture.set("/wp-json/wp/v2/posts", response: .json("[\(second),\(Self.postJSON),\(third)]", total: "3", pages: "1"))
        for (order, path) in [(ExternalSourceSortOrder.trending, "trend"), (.popular, "popularity"), (.topRated, "rated")] {
            fixture.set("/\(path)/", response: Asmr18FansFixtureResponse(body: Self.rankingHTML(path: path, slugs: slugs)))
            let first = try await provider.list(ExternalSourceListRequest(sortOrder: order, page: 1, pageSize: 2))
            XCTAssertEqual(first.items.map { $0.sourceMount?.rawWorkKey }, ["post:33562", "post:33560"])
            XCTAssertEqual(first.totalCount, 3)
            XCTAssertEqual(first.totalPages, 2)
            fixture.set("/\(path)/", response: Asmr18FansFixtureResponse(
                body: Self.rankingHTML(path: path, slugs: Array(slugs.reversed()))))
            let next = try await provider.list(ExternalSourceListRequest(sortOrder: order, page: 2, pageSize: 2))
            XCTAssertEqual(next.items.map { $0.sourceMount?.rawWorkKey }, ["post:33561"])
            XCTAssertEqual(next.page, 2)
            XCTAssertEqual(fixture.requests.filter { $0.url?.absoluteString == "https://asmr18.fans/\(path)/" }.count, 1,
                           "普通翻页必须延续同一份源站排名")
            let posts = try XCTUnwrap(fixture.requests.last { $0.url?.path == "/wp-json/wp/v2/posts" })
            let query = try queryItems(posts)
            XCTAssertEqual(query["slug"], slugs.joined(separator: ","))
            XCTAssertEqual(query["page"], "1")
            XCTAssertEqual(query["per_page"], "100")
            XCTAssertNil(query["orderby"], "榜单不能替换成 REST 日期排序")
        }
        await provider.invalidateDirectoryCache()
        let refreshed = try await provider.list(ExternalSourceListRequest(sortOrder: .trending, page: 1, pageSize: 2))
        XCTAssertEqual(refreshed.items.map { $0.sourceMount?.rawWorkKey }, ["post:33561", "post:33560"])
        XCTAssertEqual(fixture.requests.filter { $0.url?.absoluteString == "https://asmr18.fans/trend/" }.count, 2)
    }

    func testRankingSearchAndEntityFiltersApplyBeforePaginationAndRejectAudienceCombinations() async throws {
        let (provider, fixture, session) = makeProvider()
        defer { session.invalidateAndCancel(); Asmr18FansFixtureURLProtocol.remove(fixture) }
        let slugs = ["rj01708868", "rj01000002", "rj01000003"]
        fixture.set("/trend/", response: Asmr18FansFixtureResponse(body: Self.rankingHTML(path: "trend", slugs: slugs)))
        let second = Self.postJSON.replacingOccurrences(of: "33560", with: "33561")
            .replacingOccurrences(of: "rj01708868", with: "rj01000002")
        fixture.set("/wp-json/wp/v2/posts", response: .json("[\(second),\(Self.postJSON)]", total: "2", pages: "1"))
        let category = SourceEntityRef(descriptor: provider.descriptor, taxonomy: .category,
                                       termID: 3, name: "全年齢向け", slug: "allages")
        let voice = SourceEntityRef(descriptor: provider.descriptor, taxonomy: .cv,
                                    termID: 12031, name: "首藤志奈", slug: "voice")
        do {
            _ = try await provider.list(ExternalSourceListRequest(category: category, sortOrder: .trending,
                                                                  page: 1, pageSize: 20))
            XCTFail("受众分类不能与榜单叠加")
        } catch ExternalSourceError.unsupportedFilter {}
        XCTAssertTrue(fixture.requests.isEmpty, "互斥条件在请求前拒绝")
        let page = try await provider.list(ExternalSourceListRequest(keyword: "  服务器全文匹配  ",
            entity: voice, sortOrder: .trending, page: 2, pageSize: 1))
        XCTAssertEqual(page.items.map { $0.sourceMount?.rawWorkKey }, ["post:33561"])
        XCTAssertEqual(page.totalCount, 2, "分页总数来自完整榜单的筛选交集")
        let posts = try XCTUnwrap(fixture.requests.first { $0.url?.path == "/wp-json/wp/v2/posts" })
        let query = try queryItems(posts)
        XCTAssertEqual(query["slug"], slugs.joined(separator: ","))
        XCTAssertEqual(query["search"], "服务器全文匹配", "搜索不能只在卡片标题做本地包含判断")
        XCTAssertNil(query["categories"])
        XCTAssertEqual(query["cv"], "12031")
        fixture.set("/wp-json/wp/v2/posts", response: .json("[]", total: "0", pages: "0"))
        let empty = try await provider.list(ExternalSourceListRequest(keyword: "不存在",
            entity: voice, sortOrder: .trending, page: 1, pageSize: 20))
        XCTAssertTrue(empty.items.isEmpty)
        XCTAssertEqual(empty.totalCount, 0)
    }

    func testRankingParserExcludesSidebarAndScriptLinksAndRejectsChangedTemplates() throws {
        let slugs = ["rj01708868", "rj01000002"]
        let url = try XCTUnwrap(URL(string: "https://asmr18.fans/trend/"))
        let html = Self.rankingHTML(path: "trend", slugs: slugs)
        let unrelated = #"<div class="post-list"><a href="https://foreign.example/other/"><div class="post-list-image"></div></a></div>"#
        let withUnrelated = html + unrelated + "<script>var card='\(unrelated)';</script>"
        XCTAssertEqual(try Asmr18FansPageParser.parseRanking(html: withUnrelated, pageURL: url).map(\.lastPathComponent), slugs)
        for changed in [
            html.replacingOccurrences(of: "id=\"main\"", with: "id=\"changed-template\""),
            html.replacingOccurrences(of: "/trend/", with: "/popularity/"),
            html.replacingOccurrences(of: "https://asmr18.fans/allages/", with: "https://foreign.example/allages/"),
            Self.rankingHTML(path: "trend", slugs: [slugs[0], slugs[0]]),
            Self.rankingHTML(path: "trend", slugs: [])
        ] {
            XCTAssertThrowsError(try Asmr18FansPageParser.parseRanking(html: changed, pageURL: url))
        }
    }

    func testRankingsRejectMissingUnfilteredPostsAndUnexpectedPermalinks() async throws {
        let (provider, fixture, session) = makeProvider()
        defer { session.invalidateAndCancel(); Asmr18FansFixtureURLProtocol.remove(fixture) }
        fixture.set("/trend/", response: Asmr18FansFixtureResponse(
            body: Self.rankingHTML(path: "trend", slugs: ["rj01708868", "rj01000002"])))
        do {
            _ = try await provider.list(ExternalSourceListRequest(sortOrder: .trending, page: 1, pageSize: 20))
            XCTFail("未筛选榜单缺失作品时不能把截短响应显示为完整排名")
        } catch { assertMalformed(error) }
        let unrelated = Self.postJSON.replacingOccurrences(of: "rj01708868", with: "rj01000003")
        fixture.set("/wp-json/wp/v2/posts", response: .json("[\(unrelated)]", total: "1", pages: "1"))
        do {
            _ = try await provider.list(ExternalSourceListRequest(keyword: "query", sortOrder: .trending, page: 1, pageSize: 20))
            XCTFail("批量筛选被忽略后返回的榜外作品必须明确失败")
        } catch { assertMalformed(error) }
    }

    func testCompactListBatchesTermsByIDAndPreservesSourceMetadata() async throws {
        let (provider, fixture, session) = makeProvider()
        defer { session.invalidateAndCancel(); Asmr18FansFixtureURLProtocol.remove(fixture) }
        let page = try await provider.browse(page: 1, pageSize: 60)
        XCTAssertEqual(page.pageSize, 60)
        XCTAssertEqual(page.totalCount, 1)
        XCTAssertEqual(page.totalPages, 1)
        let work = try XCTUnwrap(page.items.first)
        XCTAssertEqual(work.title, "耳かき & 癒し")
        XCTAssertEqual(work.sourceMount?.rawWorkKey, "post:33560")
        XCTAssertEqual(work.sourceMount?.providerID, ExternalSourceID.asmr18FansProvider)
        XCTAssertEqual(work.sourceMount?.instanceID, ExternalSourceID.asmr18FansInstance)
        XCTAssertEqual(work.sourceMount?.catalogRJ, "RJ01708868")
        XCTAssertEqual(work.sourceMount?.coverURL?.absoluteString, Self.coverURL)
        XCTAssertNil(work.age, "受众分类不能冒充主站年龄等级")
        XCTAssertNil(work.vas)
        XCTAssertNil(work.circleId, "WordPress 实体 ID 不能写入主站实体字段")
        let metadata = try XCTUnwrap(work.externalMetadata)
        XCTAssertEqual(metadata.genres, ["ささやき", "ASMR"])
        XCTAssertEqual(metadata.categories.map(\.termID), [3])
        XCTAssertEqual(metadata.creators.map(\.name), ["首藤志奈", "彩夢ひな", "RaRo", ".␣ [Dot-Space]"])
        XCTAssertEqual(metadata.creators.map(\.taxonomy), [.cv, .cv, .circle, .circle])
        XCTAssertTrue(metadata.creators.allSatisfy { $0.descriptor == provider.descriptor })
        XCTAssertEqual(metadata.publishedDate, "2026-10-08")
        XCTAssertEqual(metadata.updatedDate, "2026-10-09")
        XCTAssertNil(metadata.releaseDate)
        XCTAssertNil(metadata.price)
        XCTAssertTrue(metadata.audioChapters.isEmpty)

        let requests = fixture.requests
        XCTAssertEqual(requests.count, 5, "每页帖子和四种术语请求，不能按卡片分别补数据")
        let post = try XCTUnwrap(requests.first { $0.url?.path == "/wp-json/wp/v2/posts" })
        let query = try queryItems(post)
        XCTAssertNil(query["_embed"])
        XCTAssertEqual(query["_fields"], "id,slug,link,title.rendered,date_gmt,modified_gmt,categories,tags,cv,circle")
        let cv = try XCTUnwrap(requests.first { $0.url?.path == "/wp-json/wp/v2/cv" })
        XCTAssertEqual(try queryItems(cv)["include"], "1164,12031")
        XCTAssertEqual(try queryItems(cv)["per_page"], "100")
        XCTAssertEqual(try queryItems(cv)["_fields"], "id,name,slug,count,link")
        for request in requests {
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), ExternalSourceRequestFactory.userAgent)
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
            XCTAssertNil(request.value(forHTTPHeaderField: "Referer"))
        }
        let categories = try await provider.fetchCategories()
        XCTAssertEqual(categories.map(\.slug), ["boys", "girls", "allages"])
        XCTAssertEqual(categories.map(\.termID), [1, 2, 3])
        _ = try await provider.browse(page: 1, pageSize: 60)
        XCTAssertEqual(fixture.requests.count, 6, "重复列表只复用术语解析缓存，仍请求当前帖子页")
    }

    func testSearchCategoryEntityAndPageShareOneRequest() async throws {
        let (provider, fixture, session) = makeProvider()
        defer { session.invalidateAndCancel(); Asmr18FansFixtureURLProtocol.remove(fixture) }
        fixture.set("/wp-json/wp/v2/posts", response: .json("[\(Self.postJSON)]", total: "3", pages: "2"))
        let category = SourceEntityRef(descriptor: provider.descriptor, taxonomy: .category,
                                       termID: 3, name: "全年齢向け", slug: "allages")
        let voice = SourceEntityRef(descriptor: provider.descriptor, taxonomy: .cv,
                                    termID: 12031, name: "首藤志奈", slug: "%e9%a6%96%e8%97%a4%e5%bf%97%e5%a5%88")
        let page = try await provider.list(ExternalSourceListRequest(keyword: "  耳かき & RJ01708868  ",
            category: category, entity: voice, page: 2, pageSize: 2))
        XCTAssertEqual(page.page, 2)
        XCTAssertEqual(page.pageSize, 2)
        XCTAssertEqual(page.totalCount, 3)
        XCTAssertEqual(page.totalPages, 2)
        let post = try XCTUnwrap(fixture.requests.first { $0.url?.path == "/wp-json/wp/v2/posts" })
        let query = try queryItems(post)
        XCTAssertEqual(query["search"], "耳かき & RJ01708868")
        XCTAssertEqual(query["categories"], "3")
        XCTAssertEqual(query["cv"], "12031")
        XCTAssertNil(query["circle"])
        XCTAssertEqual(query["page"], "2")
        XCTAssertEqual(query["per_page"], "2")
        let circle = SourceEntityRef(descriptor: provider.descriptor, taxonomy: .circle, termID: 5, name: "RaRo", slug: "raro")
        _ = try await provider.list(ExternalSourceListRequest(keyword: "RJ01708868", category: category,
                                                             entity: circle, page: 2, pageSize: 2))
        let circleRequest = try XCTUnwrap(fixture.requests.last)
        XCTAssertEqual(try queryItems(circleRequest)["circle"], "5")
        XCTAssertNil(try queryItems(circleRequest)["cv"])
    }

    func testServerIgnoringAudienceOrEntityFilterFailsExplicitly() async throws {
        let (provider, fixture, session) = makeProvider()
        defer { session.invalidateAndCancel(); Asmr18FansFixtureURLProtocol.remove(fixture) }
        let boys = SourceEntityRef(descriptor: provider.descriptor, taxonomy: .category, termID: 1, name: "男子向け", slug: "boys")
        do {
            _ = try await provider.list(ExternalSourceListRequest(keyword: "RJ01708868", category: boys, page: 1, pageSize: 60))
            XCTFail("服务器返回其他分类时不能成功显示成当前分类")
        } catch { assertMalformed(error) }
        let missingVoice = SourceEntityRef(descriptor: provider.descriptor, taxonomy: .cv, termID: 99999, name: "不存在", slug: "missing")
        do {
            _ = try await provider.list(ExternalSourceListRequest(entity: missingVoice, page: 1, pageSize: 60))
            XCTFail("实体筛选必须由服务端真正执行")
        } catch { assertMalformed(error) }
    }

    func testEmptyResultIsDistinctFromMissingOrInconsistentPagination() async throws {
        let (provider, fixture, session) = makeProvider()
        defer { session.invalidateAndCancel(); Asmr18FansFixtureURLProtocol.remove(fixture) }
        fixture.set("/wp-json/wp/v2/posts", response: .json("[]", total: "0", pages: "0"))
        let empty = try await provider.search(keyword: "不存在", page: 1, pageSize: 60)
        XCTAssertTrue(empty.items.isEmpty)
        XCTAssertEqual(empty.totalCount, 0)
        XCTAssertEqual(fixture.requests.count, 1)
        let invalidResponses: [Asmr18FansFixtureResponse] = [
            .json("[]", total: "0"),
            .json("[]", total: "-1", pages: "0"),
            .json("[]", total: "0", pages: "1"),
            .json("[\(Self.postJSON)]", total: "61", pages: "2"),
            .json("[\(Self.postJSON),\(Self.postJSON)]", total: "2", pages: "1")
        ]
        for response in invalidResponses {
            fixture.set("/wp-json/wp/v2/posts", response: response)
            do {
                _ = try await provider.browse(page: 1, pageSize: 60)
                XCTFail("损坏、截短或重复的分页不能作为正常列表")
            } catch { assertMalformed(error) }
        }
    }

    func testMissingTermsAndOversizedOrRedirectedResponsesDoNotSucceed() async throws {
        let (provider, fixture, session) = makeProvider()
        defer { session.invalidateAndCancel(); Asmr18FansFixtureURLProtocol.remove(fixture) }
        fixture.set("/wp-json/wp/v2/cv", response: .json("[]"))
        do {
            _ = try await provider.browse(page: 1, pageSize: 60)
            XCTFail("缺失的术语名称不能静默丢弃")
        } catch { assertMalformed(error) }
        fixture.set("/wp-json/wp/v2/posts", response: Asmr18FansFixtureResponse(
            body: "[]", contentType: "application/json", headers: ["Content-Length": "2097153"]))
        do {
            _ = try await provider.browse(page: 1, pageSize: 60)
            XCTFail("接新站不能提高 2 MiB 上限")
        } catch { assertMalformed(error) }
        fixture.set("/wp-json/wp/v2/posts", response: Asmr18FansFixtureResponse(
            body: "[]", contentType: "application/json", finalURL: URL(string: "https://elsewhere.example/posts")!))
        do {
            _ = try await provider.browse(page: 1, pageSize: 60)
            XCTFail("跳转到其他站不能沿用本来源身份")
        } catch { assertMalformed(error) }
    }

    func testDetailAndTracksShareActualPackedPageAndKeepTalkInMainTrack() async throws {
        let (provider, fixture, session) = makeProvider()
        defer { session.invalidateAndCancel(); Asmr18FansFixtureURLProtocol.remove(fixture) }
        let reference = SourceWorkRef(descriptor: provider.descriptor, rawWorkKey: "post:33560")
        async let requestedWork = provider.fetchWork(ref: reference)
        async let requestedTracks = provider.fetchTracks(ref: reference)
        let (work, tracks) = try await (requestedWork, requestedTracks)
        XCTAssertEqual(tracks.count, 1, "主轨内 talk 章节不能被猜成独立 FreeTalk 文件")
        let node = try XCTUnwrap(tracks.first)
        let key = try XCTUnwrap(node.sourceTrackMount?.rawTrackKey)
        XCTAssertEqual(key, "post:33560/media:cdn3.cloudintech.net/file/RJ01708868/RJ01708868.m3u8")
        XCTAssertNil(node.mediaStreamUrl)
        XCTAssertNil(node.duration)
        XCTAssertEqual(work.sourceMount?.coverURL?.absoluteString, Self.coverURL)
        let chapters = try XCTUnwrap(work.externalMetadata?.audioChapters)
        XCTAssertEqual(chapters.map(\.title), ["オープニング", "右の耳かき", "声優おまけトーク"])
        XCTAssertEqual(chapters.map(\.startTime), [0, 354, 4357])
        XCTAssertTrue(chapters.allSatisfy { $0.rawTrackKey == key })
        let resolved = try await provider.resolveMedia(track: SourceTrackRef(work: reference, rawTrackKey: key))
        XCTAssertEqual(resolved.url.absoluteString, Self.mediaURL)
        XCTAssertEqual(resolved.kind, .hls)
        XCTAssertTrue(resolved.headers.isEmpty)
        XCTAssertFalse(resolved.supportsByteRangeCache)
        XCTAssertFalse(resolved.supportsAudioEffects)
        XCTAssertNil(resolved.expiresAt)
        XCTAssertFalse(provider.descriptor.capabilities.supportsProgressiveDownload)
        XCTAssertFalse(provider.descriptor.capabilities.supportsDownload)
        XCTAssertTrue(provider.descriptor.capabilities.canNavigateEntities)
        XCTAssertEqual(fixture.requests.filter { $0.url?.absoluteString == Self.pageURL }.count, 1)
        XCTAssertEqual(fixture.requests.filter { $0.url?.path == "/wp-json/wp/v2/posts/33560" }.count, 1)
        XCTAssertEqual(node.fileExtension, "aac")
    }

    func testEnrichWorksMergesDLsiteCatalogAndEnrichTracksParsesHLSDuration() async throws {
        let (provider, fixture, session) = makeProvider()
        defer { session.invalidateAndCancel(); Asmr18FansFixtureURLProtocol.remove(fixture) }
        fixture.set("/maniax/product/info/ajax", response: .json("""
        {"RJ01708868":{"price":880,"rate_average_2dp":4.8,"rate_count":120,"dl_count":500,"regist_date":"2026-10-01 00:00:00"}}
        """))
        fixture.set("/maniax/api/=/product.json", response: .json("""
        [{"workno":"RJ01708868","work_name":"Rich Work","maker_name":"RichCircle",
          "age_category_string":"general","regist_date":"2026-10-01 00:00:00",
          "creaters":{"voice_by":[{"name":"RichCV"}]},
          "genres":[{"name":"ASMR"},{"name":"治愈"}]}]
        """))
        fixture.set("/file/RJ01708868/RJ01708868.m3u8", response: Asmr18FansFixtureResponse(body: """
        #EXTM3U
        #EXT-X-TARGETDURATION:10
        #EXTINF:10.5,
        seg0.ts
        #EXTINF:20.25,
        seg1.ts
        #EXT-X-ENDLIST
        """, contentType: "application/vnd.apple.mpegurl"))

        let page = try await provider.browse(page: 1, pageSize: 20)
        let enrichedWorks = await provider.enrichWorks(page.items)
        let enriched = try XCTUnwrap(enrichedWorks.first)
        XCTAssertEqual(enriched.title, "Rich Work")
        XCTAssertEqual(enriched.externalMetadata?.circleName, "RichCircle")
        XCTAssertEqual(enriched.externalMetadata?.voiceActors, ["RichCV"])
        XCTAssertEqual(enriched.externalMetadata?.genres, ["ASMR", "治愈"])
        XCTAssertEqual(enriched.externalMetadata?.rating, 4.8)
        XCTAssertEqual(enriched.externalMetadata?.ageRating, "general")

        let ref = SourceWorkRef(descriptor: provider.descriptor, rawWorkKey: "post:33560")
        let htmlWithoutDuration = Self.detailHTML.replacingOccurrences(of: #"data-duration="5000""#, with: "")
        fixture.set("/allages/rj01708868/", response: Asmr18FansFixtureResponse(body: htmlWithoutDuration))
        let initialTracks = try await provider.fetchTracks(ref: ref)
        XCTAssertEqual(initialTracks.first?.fileExtension, "aac")

        let enrichedTracks = await provider.enrichTracks(initialTracks, ref: ref)
        let dur = try XCTUnwrap(enrichedTracks.first?.duration)
        XCTAssertEqual(dur, 30.75, accuracy: 0.01)
    }

    func testFailuresAreNotCachedAndRefreshClearsOnlyThisClient() async throws {
        let (provider, fixture, session) = makeProvider()
        defer { session.invalidateAndCancel(); Asmr18FansFixtureURLProtocol.remove(fixture) }
        let reference = SourceWorkRef(descriptor: provider.descriptor, rawWorkKey: "post:33560")
        fixture.set("/wp-json/wp/v2/posts/33560", response: Asmr18FansFixtureResponse(body: "Forbidden", status: 403))
        do {
            _ = try await provider.fetchTracks(ref: reference)
            XCTFail("403 不应成为成功但无轨道")
        } catch { XCTAssertEqual(error as? ExternalSourceError, .blockedByProtection) }
        fixture.set("/wp-json/wp/v2/posts/33560", response: .json(Self.postJSON))
        _ = try await provider.fetchTracks(ref: reference)
        _ = try await provider.fetchWork(ref: reference)
        XCTAssertEqual(fixture.requests.filter { $0.url?.path == "/wp-json/wp/v2/posts/33560" }.count, 2)
        await provider.invalidateDirectoryCache()
        _ = try await provider.fetchWork(ref: reference)
        XCTAssertEqual(fixture.requests.filter { $0.url?.path == "/wp-json/wp/v2/posts/33560" }.count, 3)
        XCTAssertEqual(fixture.requests.filter { $0.url?.path == "/wp-json/wp/v2/cv" }.count, 2)
    }

    func testForeignEntitiesForgedKeysAndDirectoriesAreRejectedBeforeNetwork() async throws {
        let (provider, fixture, session) = makeProvider()
        defer { session.invalidateAndCancel(); Asmr18FansFixtureURLProtocol.remove(fixture) }
        for key in ["RJ01708868", "post:033560", "post:33560/../1", "post:-1"] {
            do {
                _ = try await provider.fetchWork(ref: SourceWorkRef(descriptor: provider.descriptor, rawWorkKey: key))
                XCTFail("非法作品键应在请求前被拒绝")
            } catch { XCTAssertEqual(error as? ExternalSourceError, .workNotFound) }
        }
        let foreign = JapaneseAsmrSourceProvider().descriptor
        let wrongSource = SourceEntityRef(descriptor: foreign, taxonomy: .cv, termID: 12031, name: "声優", slug: "voice")
        do {
            _ = try await provider.list(ExternalSourceListRequest(entity: wrongSource, page: 1, pageSize: 60))
            XCTFail("同号词条不得跨来源复用")
        } catch { XCTAssertEqual(error as? ExternalSourceError, .providerUnavailable) }
        do {
            _ = try await provider.list(ExternalSourceListRequest(directory: "/allages", page: 1, pageSize: 60))
            XCTFail("受众不是 AList 目录")
        } catch { XCTAssertEqual(error as? ExternalSourceError, .invalidResponse) }
        let reference = SourceWorkRef(descriptor: provider.descriptor, rawWorkKey: "post:33560")
        do {
            _ = try await provider.resolveMedia(track: SourceTrackRef(work: reference, rawTrackKey: "post:1/media:main"))
            XCTFail("其他作品曲目键不能进入当前作品解析")
        } catch { XCTAssertEqual(error as? ExternalSourceError, .mediaNotFound) }
        XCTAssertTrue(fixture.requests.isEmpty)
    }

    func testExplicitMultipleMediaKeepSeparateChapterTimelinesAndStableSignedIdentity() throws {
        let extraURL = "https://cdn3.cloudintech.net/file/RJ01708868/bonus.m3u8?token=temporary"
        let tabs = Self.tab(number: 1, title: "本編", url: Self.mediaURL, chapterID: "chapter")
            + Self.tab(number: 2, title: "特典", url: extraURL, chapterID: "chapter2")
        let chapters = #"<div id="chapter"><a data-value="354">耳かき<span>00:05:54</span></a><a data-value="0">開始</a></div><div id="chapter2"><a data-value="0">特典開始</a><a data-value="20">トーク</a></div>"#
        let parsed = try parse(Self.document(tabs: tabs, chapters: chapters))
        XCTAssertEqual(parsed.media.count, 2)
        XCTAssertEqual(parsed.media.map(\.title), ["本編", "特典"])
        XCTAssertEqual(parsed.chapters.map(\.startTime), [0, 354, 0, 20])
        XCTAssertEqual(parsed.chapters.prefix(2).map(\.rawTrackKey), Array(repeating: parsed.media[0].rawTrackKey, count: 2))
        XCTAssertEqual(parsed.chapters.suffix(2).map(\.rawTrackKey), Array(repeating: parsed.media[1].rawTrackKey, count: 2))
        XCTAssertFalse(parsed.media[1].rawTrackKey.contains("token"))
        let renewed = try parse(Self.document(tabs: tabs.replacingOccurrences(of: "token=temporary", with: "token=renewed"), chapters: chapters))
        XCTAssertEqual(parsed.media.map(\.rawTrackKey), renewed.media.map(\.rawTrackKey))
    }

    func testParserRejectsAmbiguousPlayersUnboundChaptersAndInvalidTimes() throws {
        let secondURL = "https://cdn3.cloudintech.net/file/RJ01708868/bonus.m3u8"
        let ambiguous = Self.tab(number: 1, title: "本編", url: Self.mediaURL, chapterID: "chapter")
            + Self.tab(number: 2, title: "特典", url: secondURL, chapterID: "chapter")
        XCTAssertThrowsError(try parse(Self.document(tabs: ambiguous, chapters: Self.chapters)))
        let unbound = Self.tab(number: 1, title: "本編", url: Self.mediaURL, chapterID: nil)
            + Self.tab(number: 2, title: "特典", url: secondURL, chapterID: nil)
        XCTAssertThrowsError(try parse(Self.document(tabs: unbound, chapters: Self.chapters)))
        for time in ["NaN", "Infinity", "-1"] {
            XCTAssertThrowsError(try parse(Self.detailHTML.replacingOccurrences(of: "data-value=\"354\"", with: "data-value=\"\(time)\"")))
        }
        XCTAssertThrowsError(try parse(Self.detailHTML.replacingOccurrences(of: "postid-33560", with: "postid-1")))
        XCTAssertThrowsError(try parse(Self.detailHTML.replacingOccurrences(of: Self.coverURL, with: "http://img.dlsite.jp/cover.jpg")))
        let foreignMedia = Self.tab(number: 1, title: "本編", url: "https://unrelated.example/main.m3u8", chapterID: "chapter")
        XCTAssertThrowsError(try parse(Self.document(tabs: foreignMedia, chapters: Self.chapters)))
        let bounded = Self.tab(number: 1, title: "本編", url: Self.mediaURL, chapterID: "chapter")
            .replacingOccurrences(of: "id=\"player1\"", with: "id=\"player1\" data-duration=\"10\"")
        XCTAssertThrowsError(try parse(Self.document(tabs: bounded, chapters: Self.chapters)))
    }

    func testPackedScriptIsDecodedStaticallyAndEnforcesBounds() throws {
        let decoded = try Asmr18FansPageParser.unpackScript(Self.packedScript)
        XCTAssertTrue(decoded.contains("hls.loadSource('\(Self.mediaURL)')"))
        XCTAssertTrue(decoded.contains("document.querySelector('#player1')"))
        XCTAssertTrue(decoded.contains("video.currentTime=time"))
        XCTAssertThrowsError(try Asmr18FansPageParser.unpackScript(Self.packedScript.replacingOccurrences(of: ",62,89,", with: ",63,89,")))
        XCTAssertThrowsError(try Asmr18FansPageParser.unpackScript(Self.packedScript.replacingOccurrences(of: ",62,89,", with: ",62,88,")))
        XCTAssertThrowsError(try Asmr18FansPageParser.unpackScript(String(repeating: "x", count: 128 * 1024 + 1)))
        let noMedia = Self.document(tabs: #"<label for="file1">本編</label><div class="tab_content" id="file1_content"><video id="player1"></video><script>var suggestion='https://cdn3.cloudintech.net/another.m3u8';</script></div>"#, chapters: "")
        XCTAssertThrowsError(try parse(noMedia)) { error in
            XCTAssertEqual(error as? ExternalSourceError, .mediaNotFound, "文本里出现媒体地址不等于本作品播放器声明")
        }
    }

    func testSignedPlayAPITokensAreDecodedAndResolvedEndToEnd() async throws {
        let post34767JSON = #"{"id":34767,"slug":"rj01799623","link":"https://asmr18.fans/allages/rj01799623/","title":{"rendered":"【ブルアカ】ナグサASMR"},"date_gmt":"2026-12-23T19:05:25","modified_gmt":"2026-12-24T01:00:00","categories":[3],"cv":[12031,1164],"circle":[5,3163],"tags":[21,18]}"#
        let html34767 = """
        <head><link rel="canonical" href="https://asmr18.fans/allages/rj01799623/"></head>
        <body class="single postid-34767">
        <div id="post-data"><div id="post-width"><h1>ナグサASMR</h1>
        <div class="tabs">
        <input id="file1" type="radio" name="tab_item" checked>
        <label class="tab_item" for="file1">RJ01799623</label>
        <div class="tab_content" id="file1_content">
        <video preload="metadata" id="player1" poster="\(Self.coverURL)" controls playsinline crossorigin data-hls="MzI2OTk3MTBKUg" data-file="OHUzbS4zMjY5OTcxMEpS" data-chapters="1"></video>
        </div></div>
        <div id="chapter"><a href="#" data-value="0">タイトルコール<span>00:00:00</span></a><a href="#" data-value="8">白い肌にオイルを<span>00:00:08</span></a></div>
        <script>(function(d,f){f.forEach(function(u,i){var s=d.createElement("script");if(i===f.length-1){s.setAttribute("data-api","\\/wp-content\\/themes\\/ASMR18\\/api\\/play.php");}d.head.appendChild(s);});})(document,["hls-player.js"]);</script>
        </div></div></body>
        """
        let playlistM3U8 = "#EXTM3U\n#EXTINF:60.0,\nRJ01799623_000000.ts\n#EXTINF:45.0,\nRJ01799623_000001.ts\n"
        let (provider, fixture, session) = makeProvider()
        defer {
            session.invalidateAndCancel()
            Asmr18FansFixtureURLProtocol.remove(fixture)
        }
        fixture.set("/wp-json/wp/v2/posts/34767", response: .json(post34767JSON))
        fixture.set("/allages/rj01799623/", response: Asmr18FansFixtureResponse(body: html34767))
        fixture.set("/wp-content/themes/ASMR18/api/play.php", response: .json(#"{"u":"https://hls.asmr18.fans/s/6erXbSykvfRBd4ow_rSjIg/1999999999/RJ01799623/"}"#))
        fixture.set("/s/6erXbSykvfRBd4ow_rSjIg/1999999999/RJ01799623/RJ01799623.m3u8", response: Asmr18FansFixtureResponse(body: playlistM3U8, contentType: "application/vnd.apple.mpegurl"))

        let workRef = SourceWorkRef(descriptor: provider.descriptor, rawWorkKey: "post:34767")
        let work = try await provider.fetchWork(ref: workRef)
        XCTAssertEqual(work.sourceMount?.catalogRJ, "RJ01799623")
        XCTAssertEqual(work.externalMetadata?.totalDurationSeconds, 105)
        XCTAssertEqual(work.externalMetadata?.audioChapters.map(\.startTime), [0, 8])

        let tracks = try await provider.fetchTracks(ref: workRef)
        XCTAssertEqual(tracks.count, 1)
        let rawKey = try XCTUnwrap(tracks.first?.sourceTrackMount?.rawTrackKey)
        XCTAssertEqual(rawKey, "post:34767/media:hls.asmr18.fans/RJ01799623/RJ01799623.m3u8")

        let resolved = try await provider.resolveMedia(track: SourceTrackRef(work: workRef, rawTrackKey: rawKey))
        XCTAssertEqual(resolved.url.absoluteString, "https://hls.asmr18.fans/s/6erXbSykvfRBd4ow_rSjIg/1999999999/RJ01799623/RJ01799623.m3u8")
        XCTAssertEqual(resolved.headers["Referer"], "https://asmr18.fans/allages/rj01799623/")
        XCTAssertNotNil(resolved.expiresAt)
        XCTAssertTrue(provider.descriptor.capabilities.requiresPerPlaybackMediaResolution)

        // 兼容旧版 cdn3 直链持久轨道键迁移到 2026-12-26 新版签名 HLS 协议
        let legacyKey = "post:34767/media:cdn3.cloudintech.net/2026/12/RJ01799623.m3u8"
        let legacyResolved = try await provider.resolveMedia(track: SourceTrackRef(work: workRef, rawTrackKey: legacyKey))
        XCTAssertEqual(legacyResolved.url, resolved.url)

        // 验证越权跨站 data-api 与缺失 data-file 令牌会被结构化校验拦截
        let foreignAPIHTML = html34767.replacingOccurrences(of: #"\/wp-content\/themes\/ASMR18\/api\/play.php"#, with: #"https:\/\/evil.example\/play.php"#)
        XCTAssertThrowsError(try Asmr18FansPageParser.parseDetail(html: foreignAPIHTML, pageURL: URL(string: "https://asmr18.fans/allages/rj01799623/")!, postID: 34767))
        let missingFileHTML = html34767.replacingOccurrences(of: #" data-file="OHUzbS4zMjY5OTcxMEpS""#, with: "")
        XCTAssertThrowsError(try Asmr18FansPageParser.parseDetail(html: missingFileHTML, pageURL: URL(string: "https://asmr18.fans/allages/rj01799623/")!, postID: 34767))
        let emptyAPIHTML = html34767.replacingOccurrences(of: #"\/wp-content\/themes\/ASMR18\/api\/play.php"#, with: "")
        XCTAssertThrowsError(try Asmr18FansPageParser.parseDetail(html: emptyAPIHTML, pageURL: URL(string: "https://asmr18.fans/allages/rj01799623/")!, postID: 34767))

        // 验证带 query 参数的签名基址与包含空格的路径能无损拼接且保留签名参数
        let resolvedQuery = try Asmr18FansPageParser.resolveSignedPlaylistURL(
            baseURLString: "https://hls.asmr18.fans/s/abc/1999999999/RJ01799623?token=xyz",
            filePath: "track 01.m3u8"
        )
        XCTAssertEqual(
            resolvedQuery.url.absoluteString,
            "https://hls.asmr18.fans/s/abc/1999999999/RJ01799623/track%2001.m3u8?token=xyz"
        )
    }

    func testMultiTrackPartialDurationDoesNotMaskRemainingTracks() async throws {
        let multiHTML = """
        <head><link rel="canonical" href="https://asmr18.fans/allages/rj01799623/"></head>
        <body class="single postid-34767">
        <div id="post-data"><div id="post-width"><h1>ナグサASMR</h1>
        <div class="tabs">
        <input id="file1" type="radio" name="tab_item" checked>
        <label class="tab_item" for="file1">Track 1</label>
        <div class="tab_content" id="file1_content">
        <video id="player1" src="https://cdn3.cloudintech.net/2026/12/t1.m3u8"></video>
        </div>
        <input id="file2" type="radio" name="tab_item">
        <label class="tab_item" for="file2">Track 2</label>
        <div class="tab_content" id="file2_content">
        <video id="player2" src="https://cdn3.cloudintech.net/2026/12/t2.m3u8"></video>
        </div></div></div></div></body>
        """
        let postJSON = #"{"id":34767,"slug":"rj01799623","link":"https://asmr18.fans/allages/rj01799623/","title":{"rendered":"Multi"},"date_gmt":"2026-12-23T19:05:25","modified_gmt":"2026-12-24T01:00:00","categories":[3],"cv":[12031,1164],"circle":[5,3163],"tags":[21,18]}"#
        let (provider, fixture, session) = makeProvider()
        defer {
            session.invalidateAndCancel()
            Asmr18FansFixtureURLProtocol.remove(fixture)
        }
        fixture.set("/wp-json/wp/v2/posts/34767", response: .json(postJSON))
        fixture.set("/allages/rj01799623/", response: Asmr18FansFixtureResponse(body: multiHTML))
        fixture.set("/2026/12/t1.m3u8", response: Asmr18FansFixtureResponse(body: "#EXTM3U\n#EXTINF:60.0,\na.ts\n", contentType: "application/vnd.apple.mpegurl"))
        fixture.set("/2026/12/t2.m3u8", response: Asmr18FansFixtureResponse(body: "err", status: 500))

        let work = try await provider.fetchWork(ref: SourceWorkRef(descriptor: provider.descriptor, rawWorkKey: "post:34767"))
        XCTAssertNil(work.externalMetadata?.totalDurationSeconds, "多轨作品任一分轨未解析出时长时，不得拿局部求和冒充总时长")
    }

    private func parse(_ html: String) throws -> Asmr18FansParsedDetail {
        try Asmr18FansPageParser.parseDetail(html: html, pageURL: URL(string: Self.pageURL)!, postID: 33560)
    }

    private func queryItems(_ request: URLRequest) throws -> [String: String] {
        let url = try XCTUnwrap(request.url)
        let items = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        return Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
    }

    private func assertMalformed(_ error: Error, file: StaticString = #filePath, line: UInt = #line) {
        guard let sourceError = error as? ExternalSourceError, case .malformedResponse = sourceError else {
            return XCTFail("应保留可定位的结构错误，实际为 \(error)", file: file, line: line)
        }
    }

    private func makeProvider() -> (Asmr18FansSourceProvider, Asmr18FansFixture, URLSession) {
        let fixture = Asmr18FansFixture(routes: [
            "/wp-json/wp/v2/posts": .json("[\(Self.postJSON)]", total: "1", pages: "1"),
            "/wp-json/wp/v2/posts/33560": .json(Self.postJSON),
            "/wp-json/wp/v2/categories": .json(Self.categoriesJSON, total: "3", pages: "1"),
            "/wp-json/wp/v2/cv": .json(Self.cvJSON),
            "/wp-json/wp/v2/circle": .json(Self.circleJSON),
            "/wp-json/wp/v2/tags": .json(Self.tagsJSON),
            "/allages/rj01708868/": Asmr18FansFixtureResponse(body: Self.detailHTML)
        ])
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Asmr18FansFixtureURLProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Neiro-Asmr18-Fixture": fixture.id]
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        let session = URLSession(configuration: configuration)
        Asmr18FansFixtureURLProtocol.install(fixture)
        return (Asmr18FansSourceProvider(session: session), fixture, session)
    }

    private static let pageURL = "https://asmr18.fans/allages/rj01708868/"
    private static let mediaURL = "https://cdn3.cloudintech.net/file/RJ01708868/RJ01708868.m3u8"
    private static let coverURL = "https://img.dlsite.jp/modpub/images2/work/doujin/RJ01709000/RJ01708868_img_main.jpg"

    // 2026-10-10 三榜均为 canonical + #main .post-list 的完整列表；此处仅合成排序与筛选组合。
    private static func rankingHTML(path: String, slugs: [String]) -> String {
        let cards = slugs.map {
            "<a href=\"https://asmr18.fans/allages/\($0)/\"><div class=\"post-list-image\"><img src=\"\(coverURL)\"></div><span>作品</span></a>"
        }.joined()
        return """
        <head><link rel="canonical" href="https://asmr18.fans/\(path)/"></head>
        <body><div id="container"><div id="main"><div class="post-list">\(cards)</div></div></div></body>
        """
    }

    // 2026-10-09 公开 API 的最小字段与已核验术语。调换 ID 顺序、合并已知术语以覆盖批量映射边界。
    private static let postJSON = #"{"id":33560,"slug":"rj01708868","link":"https://asmr18.fans/allages/rj01708868/","title":{"rendered":"耳かき &amp; 癒し"},"date_gmt":"2026-10-08T19:05:47","modified_gmt":"2026-10-09T01:02:03","categories":[3],"cv":[12031,1164],"circle":[5,3163],"tags":[21,18]}"#
    private static let categoriesJSON = #"[{"id":2,"name":"乙女向け","slug":"girls","count":2975,"link":"https://asmr18.fans/girls/"},{"id":3,"name":"全年齢向け","slug":"allages","count":2195,"link":"https://asmr18.fans/allages/"},{"id":1,"name":"男子向け","slug":"boys","count":27941,"link":"https://asmr18.fans/boys/"}]"#
    private static let cvJSON = #"[{"id":1164,"name":"彩夢ひな","slug":"%e5%bd%a9%e5%a4%a2%e3%81%b2%e3%81%aa","count":93,"link":"https://asmr18.fans/cv/%e5%bd%a9%e5%a4%a2%e3%81%b2%e3%81%aa/"},{"id":12031,"name":"首藤志奈","slug":"%e9%a6%96%e8%97%a4%e5%bf%97%e5%a5%88","count":3,"link":"https://asmr18.fans/cv/%e9%a6%96%e8%97%a4%e5%bf%97%e5%a5%88/"}]"#
    private static let circleJSON = #"[{"id":3163,"name":".␣ [Dot-Space]","slug":"%e2%90%a3-dot-space","count":19,"link":"https://asmr18.fans/circle/%e2%90%a3-dot-space/"},{"id":5,"name":"RaRo","slug":"raro","count":268,"link":"https://asmr18.fans/circle/raro/"}]"#
    private static let tagsJSON = #"[{"id":18,"name":"ASMR","slug":"asmr","count":10592,"link":"https://asmr18.fans/genre/asmr/"},{"id":21,"name":"ささやき","slug":"%e3%81%95%e3%81%95%e3%82%84%e3%81%8d","count":5101,"link":"https://asmr18.fans/genre/%e3%81%95%e3%81%95%e3%82%84%e3%81%8d/"}]"#

    private static let chapters = ##"<div id="chapter"><a href="#" data-value="0">オープニング<span>00:00:00</span></a><a href="#" data-value="354">右の耳かき<span>00:05:54</span></a><a href="#" data-value="4357">声優おまけトーク<span>01:12:37</span></a></div>"##
    private static var detailHTML: String {
        document(tabs: """
        <label class="tab_item" for="file1">RJ01708868</label><div class="tab_content" id="file1_content">
        <video preload="metadata" id="player1" poster="\(coverURL)" controls playsinline crossorigin></video>
        <script>\(packedScript)</script></div>
        """, chapters: chapters)
    }

    private static func document(tabs: String, chapters: String) -> String {
        """
        <head><link rel="canonical" href="\(pageURL)"></head><body class="single postid-33560">
        <div id="post-data"><div id="post-width"><h1>耳かき &amp; 癒し</h1><div class="tabs">\(tabs)</div>\(chapters)</div></div>
        <div class="related"><video id="player99" src="https://unrelated.example/recommendation.m3u8"></video></div>
        <script>var ad='<video id="player9" src="https://unrelated.example/advertising.m3u8"></video>';</script></body>
        """
    }

    // 以下双轨结构是合成边界夹具，不能作为源站已发现独立特典的证据。
    private static func tab(number: Int, title: String, url: String, chapterID: String?) -> String {
        let chapters = chapterID.map {
            "document.querySelectorAll('#\($0) a').forEach(link=>{link.addEventListener('click',e=>{const time=parseFloat(link.getAttribute('data-value'));video.currentTime=time;video.play()})});"
        } ?? ""
        return """
        <label for="file\(number)">\(title)</label><div class="tab_content" id="file\(number)_content">
        <video id="player\(number)" poster="\(coverURL)"></video>
        <script>const video=document.querySelector('#player\(number)');video.src='\(url)';\(chapters)</script></div>
        """
    }

    // 保存的实际公开 player1 脚本，仅作为字符串夹具；测试与生产均不运行它。
    private static let packedScript = #"""
    eval(function(p,a,c,k,e,d){e=function(c){return(c<a?'':e(parseInt(c/a)))+((c=c%a)>35?String.fromCharCode(c+29):c.toString(36))};if(!''.replace(/^/,String)){while(c--){d[e(c)]=k[c]||e(c)}k=[function(e){return d[e]}];e=function(){return'\\w+'};c=1};while(c--){if(k[c]){p=p.replace(new RegExp('\\b'+e(c)+'\\b','g'),k[c])}}return p}('f.b(\'1q\',()=>{7 0=f.1p(\'#1o\');c(n.1n()){7 g=h n();g.1m(\'9://m.l.k/j/8/8.i\');g.1l(0)}1k c(0.1j(\'1i/1h.1g.1f\')){0.1e=\'9://m.l.k/j/8/8.i\'}7 1d=h 1c(0,{1b:1a,19:[\'4-18\',\'4\',\'17\',\'16-6\',\'15\',\'14\',\'13-12\',\'11\',\'10\',\'Z\'],Y:X,W:{V:1,U:[1,1.5,2]}});f.T(\'#S a\').R(d=>{d.b(\'Q\',e=>{e.P();7 6=O(d.N(\'M-L\'));c(!K(6)){0.J=6;0.4()}})});0.b(\'4\',()=>{I(()=>{0.3.H=`G(\'9://F.E.D/C/B/A/z/y/x.w\')`;0.3.v=\'u\';0.3.t=\'s\';0.3.r=\'q-p\'},o)})});',62,89,'video|||style|play||time|const|RJ01708868|https||addEventListener|if|link||document|hls|new|m3u8|file|net|cloudintech|cdn3|Hls|100|repeat|no|backgroundRepeat|center|backgroundPosition|contain|backgroundSize|jpg|RJ01708868_img_main|RJ01709000|doujin|work|images2|modpub|jp|dlsite|img|url|backgroundImage|setTimeout|currentTime|isNaN|value|data|getAttribute|parseFloat|preventDefault|click|forEach|chapter|querySelectorAll|options|selected|speed|false|hideControls|settings|volume|mute|forward|fast|rewind|duration|current|progress|large|controls|true|resetOnEnd|Plyr|player|src|mpegurl|apple|vnd|application|canPlayType|else|attachMedia|loadSource|isSupported|player1|querySelector|DOMContentLoaded'.split('|'),0,{}))
    """#
}

private struct Asmr18FansFixtureResponse: Sendable {
    let body: String
    var status: Int = 200
    var contentType: String = "text/html; charset=utf-8"
    var headers: [String: String] = [:]
    var finalURL: URL?

    static func json(_ body: String, total: String? = nil, pages: String? = nil) -> Self {
        var headers: [String: String] = [:]
        headers["X-WP-Total"] = total
        headers["X-WP-TotalPages"] = pages
        return Self(body: body, contentType: "application/json", headers: headers)
    }
}

private final class Asmr18FansFixture: @unchecked Sendable {
    let id = UUID().uuidString
    private let lock = NSLock()
    private var routes: [String: Asmr18FansFixtureResponse]
    private var recorded: [URLRequest] = []
    var requests: [URLRequest] { lock.withLock { recorded } }
    init(routes: [String: Asmr18FansFixtureResponse]) { self.routes = routes }
    func set(_ path: String, response: Asmr18FansFixtureResponse) { lock.withLock { routes[path] = response } }
    func response(for request: URLRequest) -> Asmr18FansFixtureResponse {
        lock.withLock {
            recorded.append(request)
            let path = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.path }
            return routes[path ?? ""] ?? Asmr18FansFixtureResponse(body: "Fixture route missing", status: 404)
        }
    }
}

private final class Asmr18FansFixtureURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var fixtures: [String: Asmr18FansFixture] = [:]
    static func install(_ fixture: Asmr18FansFixture) { lock.withLock { fixtures[fixture.id] = fixture } }
    static func remove(_ fixture: Asmr18FansFixture) { lock.withLock { _ = fixtures.removeValue(forKey: fixture.id) } }
    override class func canInit(with request: URLRequest) -> Bool {
        request.value(forHTTPHeaderField: "X-Neiro-Asmr18-Fixture") != nil
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let token = request.value(forHTTPHeaderField: "X-Neiro-Asmr18-Fixture"),
              let fixture = Self.lock.withLock({ Self.fixtures[token] }), let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable)); return
        }
        let stub = fixture.response(for: request)
        let data = Data(stub.body.utf8)
        var headers = stub.headers
        headers["Content-Type"] = stub.contentType
        if headers["Content-Length"] == nil { headers["Content-Length"] = String(data.count) }
        guard let response = HTTPURLResponse(url: stub.finalURL ?? url, statusCode: stub.status, httpVersion: "HTTP/1.1", headerFields: headers) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse)); return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
