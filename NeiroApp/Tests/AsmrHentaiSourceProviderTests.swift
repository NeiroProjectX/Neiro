import Foundation
import XCTest
@testable import Neiro

@MainActor
final class AsmrHentaiSourceProviderTests: XCTestCase {
    func testCodecMatchesKnownWireVectorAndPreservesJapanese() throws {
        let vector = Data([130, 221, 158, 149, 221, 197, 221, 158, 221, 132])
        XCTAssertEqual(try AsmrHentaiCodec.encode(["a": "ja"]), vector)
        XCTAssertEqual(try AsmrHentaiCodec.decode([String: String].self, from: vector), ["a": "ja"])
        let text = ["a": "日本語のタイトル"]
        XCTAssertEqual(try AsmrHentaiCodec.decode([String: String].self,
            from: AsmrHentaiCodec.encode(text)), text)
        XCTAssertThrowsError(try AsmrHentaiCodec.decode([String: String].self, from: Data([0])))
    }

    func testBrowseReturnsRequestedPageWithOfficialMetadataAlreadyAttached() async throws {
        var responses: [String: AsmrHentaiFixture.Response] = [
            "/Core/Discover:0": .encoded(Self.discoverJSON(start: 245000, count: 24, pages: 2)),
            "/Core/Discover:1": .encoded(Self.discoverJSON(start: 245024, count: 1, pages: 2))
        ]
        let requestedKeys = (245020...245024).map { "RJ\($0)" }
        for key in requestedKeys {
            responses["/Core/Info:\(key)"] = .encoded(Self.infoJSON.replacingOccurrences(of: "RJ245055", with: key))
        }
        let products = Dictionary(uniqueKeysWithValues: requestedKeys.map { key in
            (key, ["work_name": "公式 \(key)", "price": 440, "regist_date": "2018-10-13 00:00:00",
                   "rate_average_2dp": 4.72, "custom_genres": ["coupon30"]] as [String: Any])
        })
        responses["/maniax/product/info/ajax"] = .json(String(decoding: try JSONSerialization.data(withJSONObject: products), as: UTF8.self))
        let (provider, fixture, session) = makeProvider(responses: responses)
        defer { session.invalidateAndCancel(); AsmrHentaiFixtureProtocol.remove(fixture) }
        let page = try await provider.browse(page: 2, pageSize: 20)
        XCTAssertEqual(page.page, 2)
        XCTAssertEqual(page.pageSize, 20)
        XCTAssertEqual(page.totalPages, 2)
        XCTAssertEqual(page.totalCount, 25, "总数使用末页真实条数")
        XCTAssertEqual(page.items.compactMap { $0.sourceMount?.rawWorkKey }, requestedKeys)
        XCTAssertEqual(page.items.map(\.title), requestedKeys.map { "公式 \($0)" })
        XCTAssertTrue(page.items.allSatisfy { $0.externalMetadata?.genres == ["メイド", "新しいタグ"] })
        XCTAssertTrue(page.items.allSatisfy { $0.externalMetadata?.price == 440 })
        XCTAssertFalse(provider.requiresListMetadataEnrichment, "完整卡片统一返回，不再首屏后逐张插入标签")
        XCTAssertEqual(page.items.first?.sourceMount?.sourcePageURL?.host, "asmrhentai.net")
        XCTAssertEqual(page.items.first?.sourceMount?.providerID, ExternalSourceID.asmrHentaiProvider)
        XCTAssertEqual(page.items.first?.sourceMount?.coverURL?.absoluteString,
                       "https://img.dlsite.jp/modpub/images2/work/doujin/RJ246000/RJ245020_img_main.jpg")
        XCTAssertEqual(fixture.sourceRequests.filter { $0.url?.path == "/Core/Info" }.count, 5,
                       "仅准备实际展示的作品，不为底层整页或计数额外读取的作品补资料")
        let productRequest = try XCTUnwrap(fixture.ajaxRequests.first)
        let query = try XCTUnwrap(URLComponents(url: XCTUnwrap(productRequest.url), resolvingAgainstBaseURL: false))
        XCTAssertEqual(query.queryItems?.first(where: { $0.name == "product_id" })?.value, requestedKeys.joined(separator: ","))
        XCTAssertEqual(fixture.ajaxRequests.count, 1, "同一页官方资料只发一个批量请求")
        let request = try XCTUnwrap(fixture.sourceRequests.first)
        let body = try requestBody(request)
        XCTAssertEqual(body["a"] as? String, "ja")
        XCTAssertEqual(body["b"] as? Int, 0)
        XCTAssertEqual(body["c"] as? Int, 0)
        XCTAssertEqual(body["d"] as? [String], [])
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.host, "newapi.asmrhentai.net")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "f/s")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
        let richRequestsBeforeRepeat = fixture.catalogRequests.filter { $0.url?.path == "/maniax/api/=/product.json" }.count
        XCTAssertGreaterThanOrEqual(richRequestsBeforeRepeat, 5)
        _ = try await provider.browse(page: 2, pageSize: 20)
        XCTAssertEqual(fixture.ajaxRequests.count, 1)
        XCTAssertEqual(fixture.catalogRequests.filter { $0.url?.path == "/maniax/api/=/product.json" }.count,
                       richRequestsBeforeRepeat,
                       "重复浏览复用 product.json 缓存")
        XCTAssertEqual(fixture.sourceRequests.count, 7, "重复浏览复用源页、详情与商品资料缓存")
    }

    func testKeywordSearchKeepsNonTitleMatchesAndRequestedPageSize() async throws {
        let (provider, fixture, session) = makeProvider(responses: [
            "/Core/Search": .encoded(#"{"a":[{"a":"RJ245055","b":"日文タイトル","c":"サークルだけ"}],"b":1}"#, contentType: "z/r"),
            "/Core/Info": .encoded(Self.infoJSON)
        ])
        defer { session.invalidateAndCancel(); AsmrHentaiFixtureProtocol.remove(fixture) }
        let page = try await provider.search(keyword: "  サークルだけ  ", page: 1, pageSize: 50)
        XCTAssertEqual(page.items.first?.sourceMount?.catalogRJ, "RJ245055", "关键词可以命中社团，不能只在标题本地过滤")
        XCTAssertEqual(page.pageSize, 50)
        XCTAssertEqual(page.totalPages, 1)
        XCTAssertEqual(page.totalCount, 1)
        XCTAssertEqual(page.items.first?.externalMetadata?.genres, ["メイド", "新しいタグ"])
        let body = try requestBody(XCTUnwrap(fixture.sourceRequests.first))
        XCTAssertEqual(body["a"] as? String, "ja")
        XCTAssertEqual(body["b"] as? String, "サークルだけ")
        XCTAssertEqual(body["c"] as? String, "")
        XCTAssertEqual(body["d"] as? [String], [])
        XCTAssertEqual(body["e"] as? Int, 0)
    }

    func testExactRJUsesValidatedInfoInsteadOfSearchRecommendations() async throws {
        let (provider, fixture, session) = makeProvider(responses: [
            "/Core/Info": .encoded(Self.infoJSON),
            "/Core/Search": .encoded(Self.unrelatedSearchJSON)
        ])
        defer { session.invalidateAndCancel(); AsmrHentaiFixtureProtocol.remove(fixture) }
        let page = try await provider.search(keyword: "  rj245055  ", page: 1, pageSize: 20)
        XCTAssertEqual(page.items.map { $0.sourceMount?.catalogRJ }, ["RJ245055"])
        XCTAssertEqual(page.totalPages, 1)
        XCTAssertEqual(page.pageSize, 20)
        XCTAssertNotNil(page.items.first?.externalMetadata, "精确查询复用已有详情与缓存，不再逐卡请求")
        XCTAssertEqual(fixture.sourceRequests.map { $0.url?.path }, ["/Core/Info"])
        let body = try requestBody(XCTUnwrap(fixture.sourceRequests.first))
        XCTAssertEqual(body["a"] as? String, "ja")
        XCTAssertEqual(body["b"] as? String, "RJ245055")
        do {
            _ = try await provider.search(keyword: "RJ245055", page: 2, pageSize: 20)
            XCTFail("唯一番号查询不能继续请求宽泛搜索的第二页")
        } catch { XCTAssertEqual(error as? ExternalSourceError, .invalidResponse) }
        XCTAssertEqual(fixture.sourceRequests.count, 1)
    }

    func testMissingExactRJIsEmptyButUnknownConflictAndMismatchedInfoRemainErrors() async throws {
        let (provider, fixture, session) = makeProvider(responses: [
            "/Core/Info": .init(status: 409, headers: ["Content-Type": "text/plain; charset=utf-8"],
                                body: Data("Asmr doesn't exist".utf8)),
            "/Core/Search": .encoded(Self.unrelatedSearchJSON)
        ])
        defer { session.invalidateAndCancel(); AsmrHentaiFixtureProtocol.remove(fixture) }
        let missing = try await provider.search(keyword: "RJ01660810", page: 1, pageSize: 20)
        XCTAssertTrue(missing.items.isEmpty, "源站明确不存在的番号不能显示截图中的五部无关作品")
        XCTAssertEqual(missing.pagination, .itemCount(0))
        fixture.set(.init(status: 409, headers: ["Content-Type": "text/plain"], body: Data("Conflict".utf8)), path: "/Core/Info")
        do {
            _ = try await provider.search(keyword: "RJ01660810", page: 1, pageSize: 20)
            XCTFail("不能把所有 409 都隐藏为空搜索结果")
        } catch { XCTAssertEqual(error as? ExternalSourceError, .remoteApplicationError(code: 409, message: "")) }
        fixture.set(.encoded(Self.infoJSON), path: "/Core/Info")
        do {
            _ = try await provider.search(keyword: "RJ01660810", page: 1, pageSize: 20)
            XCTFail("Info 返回其他番号仍须拒绝，不能作为精确命中")
        } catch { XCTAssertEqual(error as? ExternalSourceError, .malformedResponse(endpoint: "Info", field: "a/b")) }
        XCTAssertEqual(fixture.sourceRequests.map { $0.url?.path }, Array(repeating: "/Core/Info", count: 3))
    }

    func testDetailTracksAndResolverShareInfoAndKeepBothVersions() async throws {
        let (provider, fixture, session) = makeProvider(responses: ["/Core/Info": .encoded(Self.infoJSON)])
        defer { session.invalidateAndCancel(); AsmrHentaiFixtureProtocol.remove(fixture) }
        let ref = SourceWorkRef(descriptor: provider.descriptor, rawWorkKey: "RJ245055")
        async let workRequest = provider.fetchWork(ref: ref)
        async let treeRequest = provider.fetchTracks(ref: ref)
        let (work, tree) = try await (workRequest, treeRequest)

        XCTAssertEqual(work.title, "日文タイトル")
        XCTAssertEqual(work.circleName, "サークル")
        XCTAssertEqual(work.externalMetadata?.publishedDate, "2026-09-08")
        XCTAssertNil(work.externalMetadata?.releaseDate)
        XCTAssertNil(work.externalMetadata?.updatedDate)
        XCTAssertEqual(work.externalMetadata?.genres, ["メイド", "新しいタグ"])
        XCTAssertEqual(tree.map(\.title), ["通常版", "別版"])
        XCTAssertEqual(Set(tree.map(\.id)).count, 2)
        let audio = tree.flatMap { $0.flattenAudio() }
        XCTAssertEqual(audio.map(\.title), ["01 テスト", "01 テスト"])
        XCTAssertEqual(audio.compactMap { $0.sourceTrackMount?.rawTrackKey }, ["a_one", "a_two"])
        XCTAssertEqual(audio.compactMap(\.duration), [178.25, 178.25])
        XCTAssertTrue(audio.allSatisfy { $0.mediaStreamUrl == nil }, "不能绕过源站请求头解析")

        let media = try await provider.resolveMedia(track: SourceTrackRef(work: ref, rawTrackKey: "a_two"))
        XCTAssertEqual(media.url.absoluteString, "https://newapi.asmrhentai.net/storage/RJ245055/a_two.opus")
        XCTAssertEqual(media.kind, .progressiveAudio)
        XCTAssertEqual(media.headers["Referer"], "https://asmrhentai.net/")
        XCTAssertEqual(media.headers["Origin"], "https://asmrhentai.net")
        XCTAssertFalse(media.supportsByteRangeCache)
        XCTAssertTrue(media.supportsAudioEffects)
        XCTAssertEqual(fixture.sourceRequests.count, 1)

        await provider.invalidateDirectoryCache()
        _ = try await provider.fetchWork(ref: ref)
        XCTAssertEqual(fixture.sourceRequests.count, 2, "显式刷新必须重新请求 Info")
    }

    func testUnknownTrackAndPathInjectionCannotBecomeMediaURLs() async throws {
        let (provider, fixture, session) = makeProvider(responses: ["/Core/Info": .encoded(Self.infoJSON)])
        defer { session.invalidateAndCancel(); AsmrHentaiFixtureProtocol.remove(fixture) }
        let ref = SourceWorkRef(descriptor: provider.descriptor, rawWorkKey: "RJ245055")
        do {
            _ = try await provider.resolveMedia(track: SourceTrackRef(work: ref, rawTrackKey: "../a_one"))
            XCTFail("路径注入必须在请求前拒绝")
        } catch { XCTAssertEqual(error as? ExternalSourceError, .invalidResponse) }
        XCTAssertTrue(fixture.sourceRequests.isEmpty)
        do {
            _ = try await provider.resolveMedia(track: SourceTrackRef(work: ref, rawTrackKey: "a_unknown"))
            XCTFail("符合字符格式不代表属于此作品")
        } catch { XCTAssertEqual(error as? ExternalSourceError, .mediaNotFound) }
        XCTAssertEqual(fixture.sourceRequests.count, 1)
    }

    func testInvalidRequestAndForeignSourceAreRejectedBeforeNetwork() async {
        let (provider, fixture, session) = makeProvider(responses: [:])
        defer { session.invalidateAndCancel(); AsmrHentaiFixtureProtocol.remove(fixture) }
        for (page, size) in [(0, 20), (1, 0), (1, 101)] {
            do {
                _ = try await provider.browse(page: page, pageSize: size)
                XCTFail("非法分页不能访问 API")
            } catch { XCTAssertEqual(error as? ExternalSourceError, .invalidResponse) }
        }
        let foreign = ExternalSourceDescriptor(providerID: "other", instanceID: "other",
            displayName: "Other", badgeName: "Other", baseURL: URL(string: "https://example.test")!,
            capabilities: .readOnlyExternal)
        do {
            _ = try await provider.fetchWork(ref: SourceWorkRef(descriptor: foreign, rawWorkKey: "RJ245055"))
            XCTFail("不能接管其他来源身份")
        } catch { XCTAssertEqual(error as? ExternalSourceError, .invalidResponse) }
        XCTAssertTrue(fixture.sourceRequests.isEmpty)
    }

    func testAPIConflictRemainsAnErrorAndCanBeRetried() async throws {
        let (provider, fixture, session) = makeProvider(responses: [
            "/Core/Info": .init(status: 409, headers: ["Content-Type": "text/plain"], body: Data())
        ])
        defer { session.invalidateAndCancel(); AsmrHentaiFixtureProtocol.remove(fixture) }
        let ref = SourceWorkRef(descriptor: provider.descriptor, rawWorkKey: "RJ245055")
        do {
            _ = try await provider.fetchWork(ref: ref)
            XCTFail("409 不能写入成功缓存或当成空列表")
        } catch {
            XCTAssertEqual(error as? ExternalSourceError, .remoteApplicationError(code: 409, message: ""))
        }
        fixture.set(.encoded(Self.infoJSON), path: "/Core/Info")
        _ = try await provider.fetchWork(ref: ref)
        XCTAssertEqual(fixture.sourceRequests.count, 2)
    }

    func testOversizeAndMismatchedInfoFailExplicitly() async throws {
        let (provider, fixture, session) = makeProvider(responses: [
            "/Core/Info": .init(status: 200, headers: ["Content-Type": "f/s", "Content-Length": "2097153"], body: Data())
        ])
        defer { session.invalidateAndCancel(); AsmrHentaiFixtureProtocol.remove(fixture) }
        let ref = SourceWorkRef(descriptor: provider.descriptor, rawWorkKey: "RJ245055")
        do {
            _ = try await provider.fetchWork(ref: ref)
            XCTFail("超大响应须在读取前拒绝")
        } catch { XCTAssertEqual(error as? ExternalSourceError, .invalidResponse) }
        fixture.set(.encoded(Self.infoJSON.replacingOccurrences(of: "RJ245055", with: "RJ245056")), path: "/Core/Info")
        do {
            _ = try await provider.fetchWork(ref: ref)
            XCTFail("另一作品不能占用请求的缓存身份")
        } catch {
            XCTAssertEqual(error as? ExternalSourceError, .malformedResponse(endpoint: "Info", field: "a/b"))
        }
    }

    func testDLsiteBatchRejectsForeignRJAndCachesOnlyValidatedResponses() async throws {
        let (_, fixture, session) = makeProvider(responses: [
            "/maniax/product/info/ajax": .json(#"{"RJ245056":{"work_name":"別の作品","price":900}}"#)
        ])
        defer { session.invalidateAndCancel(); AsmrHentaiFixtureProtocol.remove(fixture) }
        let catalog = ExternalDLsiteMetadataClient(session: session)
        do {
            _ = try await catalog.products(for: ["RJ236312", "RJ236246"])
            XCTFail("不相关的 RJ 不能装入请求作品的缓存")
        } catch {
            XCTAssertEqual(error as? ExternalSourceError,
                           .malformedResponse(endpoint: "DLsite product/info", field: "product_id"))
        }
        fixture.set(.json(#"{"RJ236312":{"work_name":"公式資料","price":440}}"#), path: "/maniax/product/info/ajax")
        let products = try await catalog.products(for: ["RJ236312", "RJ236246"])
        XCTAssertEqual(products["RJ236312"]?.price, 440)
        XCTAssertNil(products["RJ236246"], "官方未命中的作品不能借用同批其他作品资料")
        _ = try await catalog.products(for: ["RJ236246", "RJ236312"])
        XCTAssertEqual(fixture.catalogRequests.count, 2, "失败不写缓存；成功与明确未命中均可复用")
        XCTAssertTrue(fixture.catalogRequests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == nil })
        XCTAssertTrue(fixture.catalogRequests.allSatisfy { $0.value(forHTTPHeaderField: "Cookie") == nil })
    }

    func testOptionalDLsiteFailureKeepsSourceDetailAndCanBeRetried() async throws {
        let (provider, fixture, session) = makeProvider(responses: [
            "/Core/Info": .encoded(Self.infoJSON),
            "/maniax/product/info/ajax": .init(status: 503, headers: ["Content-Type": "text/plain"], body: Data())
        ])
        defer { session.invalidateAndCancel(); AsmrHentaiFixtureProtocol.remove(fixture) }
        let ref = SourceWorkRef(descriptor: provider.descriptor, rawWorkKey: "RJ245055")
        let partial = try await provider.fetchWork(ref: ref)
        XCTAssertEqual(partial.title, "日文タイトル")
        XCTAssertEqual(partial.externalMetadata?.genres, ["メイド", "新しいタグ"])
        XCTAssertNil(partial.externalMetadata?.price)
        fixture.set(.json(#"{"RJ245055":{"work_name":"公式タイトル","price":550}}"#), path: "/maniax/product/info/ajax")
        let complete = try await provider.fetchWork(ref: ref)
        XCTAssertEqual(complete.title, "公式タイトル")
        XCTAssertEqual(complete.externalMetadata?.price, 550)
        XCTAssertEqual(complete.sourceMount?.identityKey, partial.sourceMount?.identityKey)
        XCTAssertEqual(complete.sourceMount?.rawWorkKey, "RJ245055")
        XCTAssertEqual(complete.sourceMount?.sourcePageURL?.host, "asmrhentai.net")
        XCTAssertEqual(fixture.sourceRequests.count, 1)
        XCTAssertEqual(fixture.ajaxRequests.count, 2)
    }

    func testFailedOptionalListInfoDoesNotDiscardTheSourceSummary() async throws {
        let (provider, fixture, session) = makeProvider(responses: [
            "/Core/Discover": .encoded(#"{"a":[],"b":[{"a":"RJ236312","b":"源站标题","c":"源站社团"}],"c":1}"#),
            "/Core/Info": .init(status: 503, headers: ["Content-Type": "text/plain"], body: Data()),
            "/maniax/product/info/ajax": .json(#"{"RJ236312":{"work_name":"公式标题","price":440}}"#)
        ])
        defer { session.invalidateAndCancel(); AsmrHentaiFixtureProtocol.remove(fixture) }
        let page = try await provider.browse(page: 1, pageSize: 30)
        let work = try XCTUnwrap(page.items.first)
        XCTAssertEqual(work.title, "公式标题")
        XCTAssertEqual(work.circleName, "源站社团")
        XCTAssertEqual(work.externalMetadata?.price, 440)
        XCTAssertEqual(work.externalMetadata?.genres, [])
        XCTAssertEqual(work.sourceMount?.catalogRJ, "RJ236312")
        XCTAssertEqual(work.sourceMount?.coverURL?.absoluteString,
                       "https://img.dlsite.jp/modpub/images2/work/doujin/RJ237000/RJ236312_img_main.jpg")
        XCTAssertEqual(ExternalDLsiteArtwork.coverURL(catalogRJ: "RJ236246")?.absoluteString,
                       "https://img.dlsite.jp/modpub/images2/work/doujin/RJ237000/RJ236246_img_main.jpg")
    }

    func testCancelledCatalogLookupDoesNotReturnCachedSuccess() async throws {
        let (_, fixture, session) = makeProvider(responses: [:])
        defer { session.invalidateAndCancel(); AsmrHentaiFixtureProtocol.remove(fixture) }
        let catalog = ExternalDLsiteMetadataClient(session: session)
        _ = try await catalog.products(for: ["RJ236312"])
        let request = Task { try await catalog.products(for: ["RJ236312"]) }
        request.cancel()
        do {
            _ = try await request.value
            XCTFail("取消必须向调用者传播，不能当作空资料成功返回")
        } catch is CancellationError { }
        XCTAssertEqual(fixture.catalogRequests.count, 1)
    }

    func testDLsite429CooldownShortCircuitsSubsequentRequestsAcrossInvalidate() async throws {
        let (_, fixture, session) = makeProvider(responses: [
            "/maniax/product/info/ajax": .init(
                status: 429,
                headers: ["Content-Type": "text/plain", "Retry-After": "30"],
                body: Data()
            )
        ])
        defer { session.invalidateAndCancel(); AsmrHentaiFixtureProtocol.remove(fixture) }
        let catalog = ExternalDLsiteMetadataClient(session: session, policy: .production)
        do {
            _ = try await catalog.products(for: ["RJ236312"])
            XCTFail("首次遇到 429 应抛出 rateLimited 错误并激活冷却窗口")
        } catch let error as ExternalSourceError {
            guard case .rateLimited(let retryAfter) = error else {
                return XCTFail("预期 rateLimited 错误，实际为: \(error)")
            }
            XCTAssertNotNil(retryAfter)
        }

        let throttledAjax = try await catalog.products(for: ["RJ236246"])
        XCTAssertTrue(throttledAjax.isEmpty)
        let throttledRich = try await catalog.richProduct(for: "RJ236312")
        XCTAssertNil(throttledRich)

        await catalog.invalidateCache()
        let throttledAfterInvalidate = try await catalog.products(for: ["RJ236312"])
        XCTAssertTrue(throttledAfterInvalidate.isEmpty)
        XCTAssertEqual(fixture.catalogRequests.count, 1, "冷却窗口内（含刷新缓存后）不得重复撞击 DLsite 接口")
    }

    func testDLsiteDiskCachePersistsAcrossClientInstances() async throws {
        let cacheURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("neiro_dlsite_cache_test_\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: cacheURL) }

        let (_, fixture1, session1) = makeProvider(responses: [
            "/maniax/product/info/ajax": .json(#"{"RJ236312":{"work_name":"磁盘缓存标题","price":550}}"#),
            "/maniax/api/=/product.json": .json(#"[{"workno":"RJ236312","work_name":"磁盘缓存完整标题","genres":[{"name":"治愈"}]}]"#)
        ])
        defer { session1.invalidateAndCancel(); AsmrHentaiFixtureProtocol.remove(fixture1) }

        let client1 = ExternalDLsiteMetadataClient(session: session1, policy: .isolatedTest, diskCacheURL: cacheURL)
        let ajax1 = try await client1.products(for: ["RJ236312"])
        let rich1 = try await client1.richProduct(for: "RJ236312", locale: "zh_CN")
        XCTAssertEqual(ajax1["RJ236312"]?.price, 550)
        XCTAssertEqual(rich1?.genreNames, ["治愈"])
        for _ in 0..<60 where !FileManager.default.fileExists(atPath: cacheURL.path) {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheURL.path))

        let (_, fixture2, session2) = makeProvider(responses: [:])
        defer { session2.invalidateAndCancel(); AsmrHentaiFixtureProtocol.remove(fixture2) }
        let client2 = ExternalDLsiteMetadataClient(session: session2, policy: .isolatedTest, diskCacheURL: cacheURL)
        let ajax2 = try await client2.products(for: ["RJ236312"])
        let rich2 = try await client2.richProduct(for: "RJ236312", locale: "zh_CN")
        XCTAssertEqual(ajax2["RJ236312"]?.price, 550)
        XCTAssertEqual(rich2?.normalizedTitle, "磁盘缓存完整标题")
        XCTAssertEqual(rich2?.genreNames, ["治愈"])
        XCTAssertTrue(fixture2.catalogRequests.isEmpty, "命中磁盘持久化缓存后不得重复请求 DLsite")
    }

    func testDLsiteCancelledWaiterDoesNotIssueNetworkRequest() async throws {
        let (_, fixture, session) = makeProvider(responses: [
            "/maniax/api/=/product.json": .json(#"[{"workno":"RJ236312","work_name":"First Work"}]"#)
        ])
        defer { session.invalidateAndCancel(); AsmrHentaiFixtureProtocol.remove(fixture) }
        let policy = ExternalDLsiteMetadataClient.RateLimitPolicy(
            maximumConcurrentRequests: 1,
            minimumRequestIntervalNanoseconds: 1_500_000_000,
            failureCooldownSeconds: 0
        )
        let client = ExternalDLsiteMetadataClient(session: session, policy: policy)

        let first = Task { try await client.richProduct(for: "RJ236312", locale: "zh_CN") }
        let second = Task { try await client.richProduct(for: "RJ236246", locale: "zh_CN") }
        try await Task.sleep(for: .milliseconds(40))
        second.cancel()

        let firstResult = try await first.value
        XCTAssertEqual(firstResult?.normalizedTitle, "First Work")
        do {
            _ = try await second.value
            XCTFail("取消的排队请求不得再发出网络请求")
        } catch is CancellationError { }
        XCTAssertEqual(fixture.catalogRequests.count, 1)
    }

    func testDLsiteScopedInvalidationPreservesOtherKeys() async throws {
        let (_, fixture, session) = makeProvider(responses: [
            "/maniax/product/info/ajax": .json(#"{"RJ236312":{"work_name":"Initial A","price":500},"RJ236246":{"work_name":"Initial B","price":600}}"#),
            "/maniax/api/=/product.json": .json(#"[{"workno":"RJ236312","work_name":"Rich A","genres":[{"name":"治愈"}]}]"#)
        ])
        defer { session.invalidateAndCancel(); AsmrHentaiFixtureProtocol.remove(fixture) }
        let client = ExternalDLsiteMetadataClient(session: session, policy: .isolatedTest)

        let firstAjax = try await client.products(for: ["RJ236312", "RJ236246"])
        let firstRich = try await client.richProduct(for: "RJ236312", locale: "zh_CN")
        XCTAssertEqual(firstAjax["RJ236312"]?.price, 500)
        XCTAssertEqual(firstRich?.normalizedTitle, "Rich A")
        let countAfterWarmup = fixture.catalogRequests.count

        await client.invalidateCache(forKeys: ["RJ236312"])
        let keptAjax = try await client.products(for: ["RJ236246"])
        XCTAssertEqual(keptAjax["RJ236246"]?.price, 600)
        XCTAssertEqual(fixture.catalogRequests.count, countAfterWarmup,
                       "定向失效不应清掉未指定的同池 RJ 缓存")

        fixture.set(.json(#"{"RJ236312":{"work_name":"Refreshed A","price":420}}"#), path: "/maniax/product/info/ajax")
        fixture.set(.json(#"[{"workno":"RJ236312","work_name":"Refreshed Rich A","genres":[{"name":"掏耳"}]}]"#), path: "/maniax/api/=/product.json")
        let refreshedAjax = try await client.products(for: ["RJ236312"])
        let refreshedRich = try await client.richProduct(for: "RJ236312", locale: "zh_CN")
        XCTAssertEqual(refreshedAjax["RJ236312"]?.price, 420)
        XCTAssertEqual(refreshedRich?.normalizedTitle, "Refreshed Rich A")
        XCTAssertEqual(refreshedRich?.genreNames, ["掏耳"])
        XCTAssertEqual(fixture.catalogRequests.count, countAfterWarmup + 2)
    }

    func testListRoutesLatestReleaseAndLatestUploadAndSupportsAscendingDirection() async throws {
        var responses: [String: AsmrHentaiFixture.Response] = [
            "/Core/Discover:0": .encoded(Self.discoverJSON(start: 245000, count: 24, pages: 2)),
            "/Core/Discover:1": .encoded(Self.discoverJSON(start: 245024, count: 1, pages: 2))
        ]
        for number in 245000...245024 {
            let key = "RJ\(number)"
            responses["/Core/Info:\(key)"] = .encoded(Self.infoJSON.replacingOccurrences(of: "RJ245055", with: key))
        }
        let (provider, fixture, session) = makeProvider(responses: responses)
        defer { session.invalidateAndCancel(); AsmrHentaiFixtureProtocol.remove(fixture) }

        let releasePage = try await provider.list(ExternalSourceListRequest(
            sortOrder: .latestRelease, sortDirection: .desc, page: 1, pageSize: 20
        ))
        XCTAssertEqual(releasePage.items.count, 20)
        let releaseDiscover = try XCTUnwrap(fixture.sourceRequests.first { $0.url?.path == "/Core/Discover" })
        XCTAssertEqual(try requestBody(releaseDiscover)["c"] as? Int, 1)

        let uploadAsc = try await provider.list(ExternalSourceListRequest(
            sortOrder: .latestUpload, sortDirection: .asc, page: 1, pageSize: 20
        ))
        XCTAssertEqual(uploadAsc.items.compactMap { $0.sourceMount?.catalogRJ },
                       (245005...245024).reversed().map { "RJ\($0)" })
        let uploadDiscover = try XCTUnwrap(fixture.sourceRequests.last { $0.url?.path == "/Core/Discover" })
        XCTAssertEqual(try requestBody(uploadDiscover)["c"] as? Int, 0)
    }

    func testRichDLsiteEnrichmentAndFallbackAgeAndDuration() async throws {
        let infoWithAge = Self.infoJSON.replacingOccurrences(
            of: #""c":"サークル""#,
            with: #""c":"サークル","d":"Safe""#
        )
        let (provider, fixture, session) = makeProvider(responses: [
            "/Core/Info": .encoded(infoWithAge),
            "/maniax/api/=/product.json": .json("""
            [{"workno":"RJ245055","work_name":"Rich Title","maker_name":"RichCircle",
              "age_category_string":"general","regist_date":"2019-02-05 00:00:00",
              "creaters":{"voice_by":[{"name":"CV测试"}]},
              "genres":[{"name":"ASMR"},{"name":"治愈"},{"name":"掏耳"}]}]
            """)
        ])
        defer { session.invalidateAndCancel(); AsmrHentaiFixtureProtocol.remove(fixture) }
        let work = try await provider.fetchWork(ref: SourceWorkRef(descriptor: provider.descriptor, rawWorkKey: "RJ245055"))
        XCTAssertEqual(work.title, "Rich Title")
        XCTAssertEqual(work.externalMetadata?.circleName, "RichCircle")
        XCTAssertEqual(work.externalMetadata?.voiceActors, ["CV测试"])
        XCTAssertEqual(work.externalMetadata?.genres, ["ASMR", "治愈", "掏耳"])
        XCTAssertEqual(work.externalMetadata?.ageRating, "general")
        XCTAssertEqual(work.externalMetadata?.totalDurationSeconds, 178)
    }

    func testDLsiteSupplementalFallbackCompletesMissingVoiceActorsAndMetrics() async throws {
        let html = """
        <html>
        <head><meta property="og:title" content="作品タイトル [のりしおスタジオ] | DLsite" /></head>
        <body>
        <span class="maker_name"><a href="#">のりしおスタジオ</a></span>
        <meta itemprop="ratingValue" content="4.44" />
        <meta itemprop="ratingCount" content="9" />
        <meta itemprop="price" content="1078" />
        <dl><dt>販売数</dt><dd>822</dd><dt>レビュー数</dt><dd>1</dd></dl>
        <table id="work_outline">
        <tr><th><span>声優</span></th><td>御子柴泉 / 声優B</td></tr>
        <tr><th>年齢指定</th><td><span>18禁</span></td></tr>
        <tr><th>ジャンル</th><td><div class="main_genre"><a href="#">純愛</a><a href="#">学校/学園</a></div></td></tr>
        </table>
        </body>
        </html>
        """
        let (_, fixture, session) = makeProvider(responses: [
            "/maniax/api/=/product.json": .json("""
            [{"workno":"RJ245055","work_name":"作品タイトル","maker_name":"のりしおスタジオ",
              "price":1078,"age_category_string":"adult","genres":[{"name":"純愛"}]}]
            """),
            "/maniax/work/=/product_id/RJ245055.html": .init(
                status: 200,
                headers: ["Content-Type": "text/html; charset=utf-8"],
                body: Data(html.utf8)
            ),
            "/maniax/product/info/ajax": .json("""
            {"RJ245055":{"work_name":"作品タイトル","price":1078,"dl_count":"822","rate_average_2dp":4.44,"rate_count":9,"review_count":1}}
            """)
        ])
        defer { session.invalidateAndCancel(); AsmrHentaiFixtureProtocol.remove(fixture) }
        let policy = ExternalDLsiteMetadataClient.RateLimitPolicy(
            maximumConcurrentRequests: 4,
            minimumRequestIntervalNanoseconds: 0,
            failureCooldownSeconds: 0,
            enablesSupplementalFieldFallback: true,
            incompleteCacheTTLSeconds: 180
        )
        let client = ExternalDLsiteMetadataClient(session: session, policy: policy)
        let rich = try await client.richProduct(for: "RJ245055", locale: "zh_CN")
        XCTAssertEqual(rich?.voiceActorNames, ["御子柴泉", "声優B"])
        XCTAssertEqual(rich?.dlCount, 822)
        XCTAssertEqual(rich?.reviewCount, 1)
        XCTAssertEqual(rich?.rateCount, 9)
        XCTAssertEqual(rich?.rateAverage2dp, 4.44)

        let products = try await client.products(for: ["RJ245055"])
        XCTAssertEqual(products["RJ245055"]?.dlCount, 822)
        XCTAssertEqual(products["RJ245055"]?.reviewCount, 1)
    }

    func testDLsiteInvalidateCacheRemovesDiskSnapshotAndAllowsFreshReload() async throws {
        let cacheURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("neiro_dlsite_invalidate_test_\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: cacheURL) }

        let (_, fixture1, session1) = makeProvider(responses: [
            "/maniax/product/info/ajax": .json(#"{"RJ236312":{"work_name":"旧标题","price":550,"dl_count":10,"review_count":1}}"#),
            "/maniax/api/=/product.json": .json(#"[{"workno":"RJ236312","work_name":"旧标题","maker_name":"社团","price":550,"age_category_string":"adult","creaters":{"voice_by":[{"name":"声优A"}]},"genres":[{"name":"治愈"}],"dl_count":10,"rate_average_2dp":4.5,"rate_count":2,"review_count":1}]"#)
        ])
        defer { session1.invalidateAndCancel(); AsmrHentaiFixtureProtocol.remove(fixture1) }

        let client1 = ExternalDLsiteMetadataClient(session: session1, policy: .isolatedTest, diskCacheURL: cacheURL)
        _ = try await client1.products(for: ["RJ236312"])
        _ = try await client1.richProduct(for: "RJ236312", locale: "zh_CN")
        for _ in 0..<60 where !FileManager.default.fileExists(atPath: cacheURL.path) {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheURL.path))

        await client1.invalidateCache()
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheURL.path))

        fixture1.set(.json(#"{"RJ236312":{"work_name":"新标题","price":440,"dl_count":99,"review_count":5}}"#), path: "/maniax/product/info/ajax")
        let refreshed = try await client1.products(for: ["RJ236312"])
        XCTAssertEqual(refreshed["RJ236312"]?.dlCount, 99)
        XCTAssertEqual(refreshed["RJ236312"]?.reviewCount, 5)
    }

    func testDLsiteProductsFallBackToTouchOn403AndSkipSingleMalformedItem() async throws {
        let (_, fixture, session) = makeProvider(responses: [
            "/maniax/product/info/ajax": .init(status: 403, headers: [:], body: Data()),
            "/maniax-touch/product/info/ajax": .json("""
            {
              "RJ245055": {"work_name":"正常作品","price":1078,"dl_count":822,"rate_average_2dp":4.44,"rate_count":9,"review_count":1},
              "RJ999999": {"work_name":"异常评分作品","price":550,"rate_average_2dp":9.9}
            }
            """)
        ])
        defer { session.invalidateAndCancel(); AsmrHentaiFixtureProtocol.remove(fixture) }
        let policy = ExternalDLsiteMetadataClient.RateLimitPolicy(
            maximumConcurrentRequests: 4,
            minimumRequestIntervalNanoseconds: 0,
            failureCooldownSeconds: 0,
            enablesSupplementalFieldFallback: true,
            incompleteCacheTTLSeconds: 180
        )
        let client = ExternalDLsiteMetadataClient(session: session, policy: policy)
        let products = try await client.products(for: ["RJ245055", "RJ999999"])
        XCTAssertEqual(products["RJ245055"]?.dlCount, 822)
        XCTAssertEqual(products["RJ245055"]?.reviewCount, 1)
        XCTAssertNil(products["RJ999999"])
    }

    func testDLsiteProductDocumentIdentityRejectsGeoRedirectsAndAllowsTranslations() {
        let validURL = URL(string: "https://www.dlsite.com/maniax/work/=/product_id/RJ245055.html/")
        let geoHomeURL = URL(string: "https://www.dlsite.com/home/")
        let wrongRJHTML = """
        <html><head><link rel="canonical" href="https://www.dlsite.com/maniax/work/=/product_id/RJ999999.html/" /></head></html>
        """
        let translationURL = URL(string: "https://www.dlsite.com/maniax/work/=/product_id/RJ123456.html/?translation=RJ245055")
        let translationHTML = """
        <html><head><meta property="og:url" content="https://www.dlsite.com/maniax/work/=/product_id/RJ123456.html/?translation=RJ245055" /></head></html>
        """

        XCTAssertFalse(
            ExternalDLsiteMetadataClient.matchesRequestedProductDocument(
                key: "RJ245055",
                responseURL: geoHomeURL,
                html: "<html><head><meta property=\"og:title\" content=\"DLsite\" /></head></html>"
            )
        )
        XCTAssertFalse(
            ExternalDLsiteMetadataClient.matchesRequestedProductDocument(
                key: "RJ245055",
                responseURL: validURL,
                html: wrongRJHTML
            )
        )
        XCTAssertTrue(
            ExternalDLsiteMetadataClient.matchesRequestedProductDocument(
                key: "RJ245055",
                responseURL: translationURL,
                html: translationHTML
            )
        )
    }

    func testDLsiteListModeSkipsHTMLAndDetailModeUpgradesSameIncompleteEntry() async throws {
        let html = """
        <html>
        <head><meta property="og:title" content="升级标题 [升级社团] | DLsite" /></head>
        <body>
        <span class="maker_name"><a href="#">升级社团</a></span>
        <table id="work_outline">
        <tr><th>声優</th><td>御子柴泉</td></tr>
        <tr><th>ジャンル</th><td><div class="main_genre"><a href="#">純愛</a></div></td></tr>
        </table>
        </body>
        </html>
        """
        let (_, fixture, session) = makeProvider(responses: [
            "/maniax/api/=/product.json": .json("""
            [{"workno":"RJ245055","work_name":"列表基础标题","maker_name":"列表社团",
              "price":1078,"age_category_string":"adult","genres":[{"name":"純愛"}]}]
            """),
            "/maniax/work/=/product_id/RJ245055.html": .init(
                status: 200,
                headers: ["Content-Type": "text/html; charset=utf-8"],
                body: Data(html.utf8)
            )
        ])
        defer { session.invalidateAndCancel(); AsmrHentaiFixtureProtocol.remove(fixture) }

        let policy = ExternalDLsiteMetadataClient.RateLimitPolicy(
            maximumConcurrentRequests: 4,
            minimumRequestIntervalNanoseconds: 0,
            failureCooldownSeconds: 0,
            enablesSupplementalFieldFallback: true,
            incompleteCacheTTLSeconds: 180
        )
        let client = ExternalDLsiteMetadataClient(session: session, policy: policy)

        let listResult = try await client.richProduct(for: "RJ245055", locale: "zh_CN", allowHTMLFallback: false)
        XCTAssertEqual(listResult?.normalizedTitle, "列表基础标题")
        XCTAssertEqual(listResult?.voiceActorNames, [])
        let htmlHitsDuringList = fixture.catalogRequests.filter { $0.url?.path.contains(".html") == true }.count
        XCTAssertEqual(htmlHitsDuringList, 0, "列表批量补全不应发出完整网页请求")

        let detailResult = try await client.richProduct(for: "RJ245055", locale: "zh_CN", allowHTMLFallback: true)
        XCTAssertEqual(detailResult?.voiceActorNames, ["御子柴泉"], "详情页打开时应立刻绕过未带网页兜底的不完整缓存并用 HTML 补齐")
        let htmlHitsAfterDetail = fixture.catalogRequests.filter { $0.url?.path.contains(".html") == true }.count
        XCTAssertGreaterThan(htmlHitsAfterDetail, 0)
    }

    func testEnrichTracksPopulatesByteSizesFromRangeAndInfersOpusExtension() async throws {
        let (provider, fixture, session) = makeProvider(responses: [
            "/Core/Info": .encoded(Self.infoJSON),
            "/storage/RJ245055/a_one.opus": .init(
                status: 206,
                headers: ["Content-Type": "audio/ogg", "Content-Range": "bytes 0-0/5312458"],
                body: Data([0x4F])
            ),
            "/storage/RJ245055/a_two.opus": .init(status: 404, headers: [:], body: Data())
        ])
        defer { session.invalidateAndCancel(); AsmrHentaiFixtureProtocol.remove(fixture) }
        let ref = SourceWorkRef(descriptor: provider.descriptor, rawWorkKey: "RJ245055")
        let initial = try await provider.fetchTracks(ref: ref)
        XCTAssertEqual(initial.flatMap { $0.flattenAudio() }.map(\.fileExtension), ["opus", "opus"])

        let enriched = await provider.enrichTracks(initial, ref: ref)
        let audio = enriched.flatMap { $0.flattenAudio() }
        XCTAssertEqual(audio.map(\.size), [5_312_458, nil])
        XCTAssertEqual(audio.map(\.title), ["01 テスト", "01 テスト"])
    }

    func testAscendingShortUpstreamPageDoesNotTrapOutOfBounds() async throws {
        var responses: [String: AsmrHentaiFixture.Response] = [
            "/Core/Discover:0": .encoded(Self.discoverJSON(start: 245000, count: 24, pages: 2)),
            "/Core/Discover:1": .encoded(Self.discoverJSON(start: 245024, count: 1, pages: 2)),
            "/Core/Search:0": .encoded(#"{"a":[{"a":"RJ245055","b":"ShortPageWork"}],"b":1}"#)
        ]
        for number in 245000...245024 {
            let key = "RJ\(number)"
            responses["/Core/Info:\(key)"] = .encoded(Self.infoJSON.replacingOccurrences(of: "RJ245055", with: key))
        }
        responses["/Core/Info:RJ245055"] = .encoded(Self.infoJSON)
        let (provider, fixture, session) = makeProvider(responses: responses)
        defer { session.invalidateAndCancel(); AsmrHentaiFixtureProtocol.remove(fixture) }

        let discoverFirst = try await provider.list(ExternalSourceListRequest(
            sortOrder: .latest,
            sortDirection: .asc,
            page: 1,
            pageSize: 20
        ))
        XCTAssertEqual(discoverFirst.totalCount, 25)
        XCTAssertEqual(discoverFirst.items.count, 20)

        let discoverTail = try await provider.list(ExternalSourceListRequest(
            sortOrder: .latest,
            sortDirection: .asc,
            page: 2,
            pageSize: 24
        ))
        XCTAssertEqual(discoverTail.totalCount, 25)
        XCTAssertEqual(discoverTail.items.compactMap { $0.sourceMount?.catalogRJ }, ["RJ245000"])

        let shortSearch = try await provider.list(ExternalSourceListRequest(
            keyword: "shortpage",
            sortOrder: .latest,
            sortDirection: .asc,
            page: 1,
            pageSize: 20
        ))
        XCTAssertEqual(shortSearch.totalCount, 1)
        XCTAssertEqual(shortSearch.items.compactMap { $0.sourceMount?.catalogRJ }, ["RJ245055"])
    }

    private func makeProvider(responses: [String: AsmrHentaiFixture.Response])
        -> (AsmrHentaiSourceProvider, AsmrHentaiFixture, URLSession) {
        let defaults: [String: AsmrHentaiFixture.Response] = [
            "/maniax/product/info/ajax": .json("[]"),
            "/maniax/api/=/product.json": .json("[]")
        ]
        let fixture = AsmrHentaiFixture(responses: defaults.merging(responses) { _, provided in provided })
        AsmrHentaiFixtureProtocol.register(fixture)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AsmrHentaiFixtureProtocol.self]
        config.httpAdditionalHeaders = ["X-AsmrHentai-Test": fixture.identifier]
        let session = URLSession(configuration: config)
        return (AsmrHentaiSourceProvider(session: session), fixture, session)
    }

    private func requestBody(_ request: URLRequest) throws -> [String: Any] {
        let data = try XCTUnwrap(request.httpBody)
        let json = Data(data.reversed().map { ~$0 })
        return try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? [String: Any])
    }

    private static let infoJSON = """
    {"a":"RJ245055","b":"日文タイトル","c":"サークル","e":1788868800,"f":["Maid","新しいタグ"],
     "h":[{"a":"","b":[],"c":[
       {"a":"通常版","b":[{"a":"a_one","b":"01 テスト","c":178.25}],"c":[]},
       {"a":"別版","b":[{"a":"a_two","b":"01 テスト","c":178.25}],"c":[]}
     ]}]}
    """

    private static func discoverJSON(start: Int, count: Int, pages: Int) -> String {
        let works = (start..<(start + count)).map { number in
            "{\"a\":\"RJ\(number)\",\"b\":\"日文タイトル\",\"c\":\"サークル\"}"
        }.joined(separator: ",")
        return "{\"a\":[],\"b\":[\(works)],\"c\":\(pages)}"
    }

    // 2026-10-10 用 RJ01660810 实测 Search 返回的五个无关番号；标题不影响此回归。
    private static let unrelatedSearchJSON = #"{"a":[{"a":"RJ01028503","b":"甲"},{"a":"RJ01127249","b":"乙"},{"a":"RJ01409750","b":"丙"},{"a":"RJ106874","b":"丁"},{"a":"RJ01291669","b":"戊"}],"b":1}"#
}

private final class AsmrHentaiFixture: @unchecked Sendable {
    struct Response {
        let status: Int
        let headers: [String: String]
        let body: Data
        static func encoded(_ json: String, contentType: String = "f/s") -> Response {
            Response(status: 200, headers: ["Content-Type": contentType],
                     body: Data(json.utf8.reversed().map { ~$0 }))
        }
        static func json(_ json: String) -> Response {
            Response(status: 200, headers: ["Content-Type": "application/json"], body: Data(json.utf8))
        }
    }
    let identifier = UUID().uuidString
    private let lock = NSLock()
    private var responses: [String: Response]
    private var recorded: [URLRequest] = []
    init(responses: [String: Response]) { self.responses = responses }
    var requests: [URLRequest] {
        lock.lock(); defer { lock.unlock() }
        return recorded
    }
    var sourceRequests: [URLRequest] { requests.filter { $0.url?.host == "newapi.asmrhentai.net" } }
    var catalogRequests: [URLRequest] { requests.filter { $0.url?.host == "www.dlsite.com" } }
    var ajaxRequests: [URLRequest] { catalogRequests.filter { $0.url?.path == "/maniax/product/info/ajax" } }
    func set(_ response: Response, path: String) {
        lock.lock(); defer { lock.unlock() }
        responses[path] = response
    }
    func response(for request: URLRequest) -> Response? {
        var copy = request
        if copy.httpBody == nil, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var body = Data()
            var buffer = [UInt8](repeating: 0, count: 1_024)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                body.append(contentsOf: buffer.prefix(count))
            }
            copy.httpBody = body
        }
        lock.lock(); defer { lock.unlock() }
        recorded.append(copy)
        let path = request.url?.path ?? ""
        if let body = copy.httpBody,
           let json = try? JSONSerialization.jsonObject(with: Data(body.reversed().map { ~$0 })) as? [String: Any],
           let sourceKey = json[path == "/Core/Search" ? "e" : "b"],
           let response = responses[path + ":" + String(describing: sourceKey)] {
            return response
        }
        return responses[path]
    }
}

private final class AsmrHentaiFixtureProtocol: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var fixtures: [String: AsmrHentaiFixture] = [:]
    static func register(_ fixture: AsmrHentaiFixture) {
        lock.lock(); defer { lock.unlock() }
        fixtures[fixture.identifier] = fixture
    }
    static func remove(_ fixture: AsmrHentaiFixture) {
        lock.lock(); defer { lock.unlock() }
        fixtures[fixture.identifier] = nil
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock()
        let fixture = request.value(forHTTPHeaderField: "X-AsmrHentai-Test").flatMap { Self.fixtures[$0] }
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
