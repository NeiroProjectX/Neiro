import Foundation
import WebKit
import XCTest
@testable import Neiro

@MainActor
final class JapaneseAsmrSourceProviderTests: XCTestCase {
    func testBrowsePreservesJapaneseTitleLazyCoverAndRealPageCount() async throws {
        let (provider, fixture, session) = makeProvider(html: Self.listHTML)
        defer { session.invalidateAndCancel(); JapaneseAsmrFixtureURLProtocol.remove(fixture) }
        let page = try await provider.browse(page: 1, pageSize: 20)
        XCTAssertEqual(page.page, 1)
        XCTAssertEqual(page.pageSize, 20)
        XCTAssertEqual(page.totalPages, 1)
        XCTAssertEqual(page.totalCount, 1)
        let work = try XCTUnwrap(page.items.first)
        XCTAssertEqual(work.title, "癒しのお泊り & 耳かき")
        XCTAssertEqual(work.sourceMount?.rawWorkKey, "post:151342")
        XCTAssertEqual(work.sourceMount?.catalogRJ, "RJ01726738")
        XCTAssertEqual(work.sourceMount?.coverURL?.absoluteString, Self.coverURL)
        XCTAssertEqual(work.externalMetadata?.publishedDate, "2026-10-08")
        XCTAssertEqual(work.externalMetadata?.genres, ["RaRo", "SFW"])
        XCTAssertNil(work.externalMetadata?.releaseDate)
        XCTAssertNil(work.externalMetadata?.updatedDate)
        XCTAssertEqual(fixture.requests.count, 1)
        let request = try XCTUnwrap(fixture.requests.first)
        XCTAssertEqual(request.url?.absoluteString, "https://japaneseasmr.com/")
        XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), ExternalSourceRequestFactory.userAgent)
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
    }

    func testSearchUsesPublicFormAndDistinguishesEmptySearchFromBrokenHTML() async throws {
        let (provider, fixture, session) = makeProvider(html: Self.listHTML)
        defer { session.invalidateAndCancel(); JapaneseAsmrFixtureURLProtocol.remove(fixture) }
        _ = try await provider.search(keyword: "  耳かき & RJ01726738  ", page: 1, pageSize: 20)
        let url = try XCTUnwrap(fixture.requests.first?.url)
        XCTAssertEqual(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                       [URLQueryItem(name: "s", value: "耳かき & RJ01726738")])
        fixture.set(html: #"<body class="search search-no-results"><ul class="site-archive-posts"></ul></body>"#)
        let empty = try await provider.search(keyword: "不存在", page: 1, pageSize: 20)
        XCTAssertTrue(empty.items.isEmpty)
        fixture.set(html: "<html><title>Just a moment...</title></html>")
        do {
            _ = try await provider.search(keyword: "耳かき", page: 1, pageSize: 20)
            XCTFail("200 错误页不能成为空搜索成功")
        } catch {
            guard let sourceError = error as? ExternalSourceError,
                  case .malformedResponse = sourceError else {
                return XCTFail("应保留可定位的 HTML 错误：\(error)")
            }
        }
    }

    func testDetailAndTracksShareOnePageAndKeepOnlyTheRealMainAudio() async throws {
        let (provider, fixture, session) = makeProvider(html: Self.detailHTML)
        defer { session.invalidateAndCancel(); JapaneseAsmrFixtureURLProtocol.remove(fixture) }
        let reference = SourceWorkRef(descriptor: provider.descriptor, rawWorkKey: "post:151342")
        async let requestedWork = provider.fetchWork(ref: reference)
        async let requestedTracks = provider.fetchTracks(ref: reference)
        let (work, tracks) = try await (requestedWork, requestedTracks)
        XCTAssertEqual(work.title, "癒しのお泊り & 耳かき")
        XCTAssertEqual(work.externalMetadata?.genres, ["ASMR", "癒し", "耳かき"])
        XCTAssertEqual(work.externalMetadata?.publishedDate, "2026-10-08")
        XCTAssertEqual(work.externalMetadata?.updatedDate, "2026/10/09")
        XCTAssertNil(work.externalMetadata?.sourceModifiedAt, "日期粒度不能伪造为带时分的修改时间")
        XCTAssertEqual(work.externalMetadata?.audioChapters.map(\.title), ["第一章", "第二章"])
        XCTAssertEqual(work.externalMetadata?.audioChapters.map(\.startTime), [0, 313])
        XCTAssertEqual(tracks.count, 1, "两套播放器和章节不得重复生成音轨")
        let node = try XCTUnwrap(tracks.first)
        XCTAssertEqual(node.type, .audio)
        XCTAssertEqual(node.title, "本編")
        XCTAssertNil(node.mediaStreamUrl, "由统一解析入口附带请求头后安装")
        XCTAssertNil(node.duration, "网页章节不是完整音频时长")
        let rawKey = try XCTUnwrap(node.sourceTrackMount?.rawTrackKey)
        let media = try await provider.resolveMedia(track: SourceTrackRef(work: reference, rawTrackKey: rawKey))
        XCTAssertEqual(media.url.absoluteString, Self.mediaURL)
        XCTAssertEqual(media.kind, .hls)
        XCTAssertEqual(media.headers, ["Referer": "https://japaneseasmr.com/"])
        XCTAssertEqual(media.userAgent, ExternalSourceRequestFactory.userAgent)
        XCTAssertFalse(media.supportsByteRangeCache)
        XCTAssertFalse(media.supportsAudioEffects)
        XCTAssertEqual(fixture.requests.count, 1)
        XCTAssertEqual(work.sourceMount?.providerID, ExternalSourceID.japaneseAsmrProvider)
        let mount = try XCTUnwrap(work.sourceMount)
        let track = try XCTUnwrap(AudioTrack.external(from: node, work: work, mount: mount,
                                                     capabilities: provider.descriptor.capabilities,
                                                     workTitle: work.title,
                                                     sourceTrackRef: SourceTrackRef(work: reference, rawTrackKey: rawKey)))
        let artworkURL = try XCTUnwrap(track.artworkUrl.flatMap(URL.init(string:)))
        XCTAssertEqual(artworkURL.absoluteString, Self.coverURL, "列表、详情和播放器共用已验证可访问的官方封面")
        let artworkRequest = ImageLoader.makeImageRequest(artworkURL, sourceContext: track.imageRequestContext)
        XCTAssertNil(artworkRequest.value(forHTTPHeaderField: "Referer"))
    }

    func testLegacySelectSourceSingleAndMultiTrackPagesWithSpacesAreParsedAndPlayable() async throws {
        let legacyMultiTrackHTML = """
        <body><h1 class="page-title">【耳舐め】人間牧場 Legacy</h1>
        <div class="entry-content">
          <div id="cleanp_audio" class="cleanPlayer">
            <video title="Track 1" descr="トラック1" poster="https://pic.weeabo0.xyz/RJ364671_img_main.jpg">
              <source src="https://v.weeab0o.xyz/RJ364671.mp3" type="audio/mpeg"/>
              <source src="https://v.weeab0o.xyz/RJ364671.m4a" type="audio/mp4"/>
            </video>
            <video title="Track 2" descr="トラック2" poster="https://pic.weeabo0.xyz/RJ364671_img_main.jpg">
              <source src="https://v.weeab0o.xyz/RJ364671 2.mp3" type="audio/mpeg"/>
              <source src="https://v.weeab0o.xyz/RJ364671 2.m4a" type="audio/mp4"/>
            </video>
          </div>
          <div class="audio_main" id="audioplayer">
            <audio controls><source id="a_mp3" src="https://v.weeab0o.xyz/RJ364671.mp3"><source id="a_m4a" src="https://v.weeab0o.xyz/RJ364671.m4a"></audio>
            <audio controls><source id="b_mp3" src="https://v.weeab0o.xyz/RJ364671 2.mp3"><source id="b_m4a" src="https://v.weeab0o.xyz/RJ364671 2.m4a"></audio>
          </div>
        </div></body>
        """
        let (provider, fixture, session) = makeProvider(html: legacyMultiTrackHTML)
        defer { session.invalidateAndCancel(); JapaneseAsmrFixtureURLProtocol.remove(fixture) }
        let reference = SourceWorkRef(descriptor: provider.descriptor, rawWorkKey: "post:57913")
        let tracks = try await provider.fetchTracks(ref: reference)
        XCTAssertEqual(tracks.count, 2, "旧版镜像 <audio> 不得重复生成音轨，同时保留完整多轨")
        XCTAssertEqual(tracks.map(\.title), ["Track 1.mp3", "Track 2.mp3"])
        let firstKey = try XCTUnwrap(tracks[0].sourceTrackMount?.rawTrackKey)
        let secondKey = try XCTUnwrap(tracks[1].sourceTrackMount?.rawTrackKey)
        let media1 = try await provider.resolveMedia(track: SourceTrackRef(work: reference, rawTrackKey: firstKey))
        let media2 = try await provider.resolveMedia(track: SourceTrackRef(work: reference, rawTrackKey: secondKey))
        XCTAssertEqual(media1.url.absoluteString, "https://v.weeab0o.xyz/RJ364671.mp3")
        XCTAssertEqual(media1.kind, .progressiveAudio)
        XCTAssertTrue(media1.supportsAudioEffects)
        XCTAssertEqual(media2.url.absoluteString, "https://v.weeab0o.xyz/RJ364671%202.mp3")
    }

    func testChallengeRequiresExplicitRetryOfTheOriginalPage() async throws {
        let (provider, fixture, session) = makeProvider(html: Self.challengeHTML, status: 403,
                                                      headers: ["cf-mitigated": "challenge"])
        defer { session.invalidateAndCancel(); JapaneseAsmrFixtureURLProtocol.remove(fixture) }
        let requestedURL = try XCTUnwrap(URL(string: "https://japaneseasmr.com/page/2/?s=ear"))
        for attempt in 1...2 {
            do {
                _ = try await provider.search(keyword: "ear", page: 2, pageSize: 20)
                XCTFail("挑战页不得作为作品列表返回")
            } catch {
                XCTAssertEqual(error as? ExternalSourceError, .browserVerificationRequired(sourcePageURL: requestedURL))
            }
            XCTAssertEqual(fixture.requests.count, attempt, "等待用户正常验证，不自动重试挑战")
            fixture.set(html: Self.challengeHTML)
        }
        fixture.set(html: Self.listingHTML(page: 2, totalPages: 2, count: 14))
        let recovered = try await provider.search(keyword: "ear", page: 2, pageSize: 20)
        XCTAssertEqual(recovered.page, 2)
        XCTAssertEqual(recovered.items.count, 8)
        XCTAssertEqual(recovered.pageSize, 20)
        XCTAssertEqual(recovered.totalCount, 28)
        XCTAssertEqual(fixture.requests.count, 3)
        XCTAssertTrue(fixture.requests.allSatisfy { $0.url == requestedURL })
    }

    func testOrdinaryPageMentioningChallengeTermsIsNotBlocked() async throws {
        let html = "<title>Japanese ASMR</title>" + Self.listHTML + """
        <script>window._cf_chl_opt = {}; var note = 'Just a moment... /cdn-cgi/challenge-platform/';</script>
        """
        let (provider, fixture, session) = makeProvider(html: html)
        defer { session.invalidateAndCancel(); JapaneseAsmrFixtureURLProtocol.remove(fixture) }
        let page = try await provider.browse(page: 1, pageSize: 20)
        XCTAssertEqual(page.items.count, 1)
    }

    func testVerifiedHTMLRequestsKeepCookieIsolatedFromMediaAndRefresh() async throws {
        let verification = JapaneseAsmrVerificationSession()
        try verification.setBrowserUserAgent("MobileDevice/WebKitVerifier")
        for name in ["cf_clearance", "wordpress_logged_in"] {
            let cookie = try XCTUnwrap(HTTPCookie(properties: [.name: name, .value: "test-value",
                .domain: ".japaneseasmr.com", .path: "/", .secure: "TRUE", .expires: Date().addingTimeInterval(60)]))
            await withCheckedContinuation { continuation in
                verification.dataStore.httpCookieStore.setCookie(cookie) { continuation.resume() }
            }
        }
        let (provider, fixture, session) = makeProvider(html: Self.detailHTML, verificationSession: verification)
        defer { session.invalidateAndCancel(); JapaneseAsmrFixtureURLProtocol.remove(fixture) }
        let reference = SourceWorkRef(descriptor: provider.descriptor, rawWorkKey: "post:151342")
        let media = try await provider.resolveMedia(track: SourceTrackRef(work: reference, rawTrackKey: "post:151342/audio:main"))
        let request = try XCTUnwrap(fixture.requests.first)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "cf_clearance=test-value")
        XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "MobileDevice/WebKitVerifier")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertFalse(request.httpShouldHandleCookies)
        XCTAssertNil(media.headers["Cookie"], "媒体 CDN 不得获得网页验证 Cookie")
        await provider.invalidateDirectoryCache()
        _ = try await provider.fetchWork(ref: reference)
        XCTAssertEqual(fixture.requests.count, 2)
        XCTAssertEqual(fixture.requests.last?.value(forHTTPHeaderField: "Cookie"), "cf_clearance=test-value",
                       "重试清的是来源解析缓存，不能清刚完成的浏览器验证")
    }

    func testDetailViewModelPreservesChallengeURLAndRecoversAfterExplicitRefresh() async throws {
        let (provider, fixture, session) = makeProvider(html: Self.challengeHTML, status: 403,
                                                      headers: ["cf-mitigated": "challenge"])
        defer { session.invalidateAndCancel(); JapaneseAsmrFixtureURLProtocol.remove(fixture) }
        let suite = "JapaneseAsmrSourceProviderTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ExternalSourcesSettings(defaults: defaults)
        settings.setEnabled(true)
        let registry = ExternalSourceRegistry(settings: settings)
        registry.register(provider)
        let detailURL = try XCTUnwrap(URL(string: "https://japaneseasmr.com/151342/"))
        let mount = SourceMountIdentity(providerID: provider.descriptor.providerID,
            instanceID: provider.descriptor.instanceID, rawWorkKey: "post:151342", catalogRJ: "RJ01726738",
            sourcePageURL: detailURL, coverURL: nil)
        let initial = try Work(id: 0, title: "外源详情", sourceId: "RJ01726738", sourceMount: mount)
        let work = try XCTUnwrap(registry.stampLocalID(initial, mount: mount))
        let vm = WorkDetailViewModel(work: work, api: AsmrAPI(), externalSources: registry)

        await vm.load()
        XCTAssertEqual(vm.browserVerificationURL, detailURL)
        XCTAssertNotNil(vm.error)
        XCTAssertTrue(vm.audioTracks.isEmpty)
        let requestsBeforeRetry = fixture.requests.count
        XCTAssertGreaterThan(requestsBeforeRetry, 0)

        fixture.set(html: Self.detailHTML)
        await vm.load(refreshSource: true)
        XCTAssertNil(vm.error)
        XCTAssertNil(vm.browserVerificationURL)
        XCTAssertEqual(vm.audioTracks.count, 1)
        XCTAssertEqual(vm.work?.sourceMount?.identityKey, mount.identityKey)
        XCTAssertGreaterThan(fixture.requests.count, requestsBeforeRetry)
        let originRequests = fixture.requests.filter { $0.url?.host == "japaneseasmr.com" }
        XCTAssertFalse(originRequests.isEmpty)
        XCTAssertTrue(originRequests.allSatisfy { $0.url == detailURL })
        XCTAssertTrue(fixture.requests.allSatisfy {
            $0.url == detailURL || $0.url?.absoluteString == Self.mediaURL
        })
    }

    func testFailedPagesAreNotCachedAndRefreshActuallyReloads() async throws {
        let (provider, fixture, session) = makeProvider(html: "Forbidden", status: 403)
        defer { session.invalidateAndCancel(); JapaneseAsmrFixtureURLProtocol.remove(fixture) }
        let reference = SourceWorkRef(descriptor: provider.descriptor, rawWorkKey: "post:151342")
        do {
            _ = try await provider.fetchTracks(ref: reference)
            XCTFail("403 不能变为空曲目列表")
        } catch { XCTAssertEqual(error as? ExternalSourceError, .blockedByProtection) }
        fixture.set(html: Self.detailHTML)
        let tracks = try await provider.fetchTracks(ref: reference)
        XCTAssertEqual(tracks.count, 1)
        await provider.invalidateDirectoryCache()
        _ = try await provider.fetchWork(ref: reference)
        XCTAssertEqual(fixture.requests.count, 3)
    }

    func testRejectsForgedKeysAndDoesNotInventAnRJMediaFallback() async throws {
        let (provider, fixture, session) = makeProvider(html: Self.detailHTML)
        defer { session.invalidateAndCancel(); JapaneseAsmrFixtureURLProtocol.remove(fixture) }
        let reference = SourceWorkRef(descriptor: provider.descriptor, rawWorkKey: "post:151342")
        for key in ["RJ01726738", "post:0151342", "post:151342/../1"] {
            do {
                _ = try await provider.fetchWork(ref: SourceWorkRef(descriptor: provider.descriptor, rawWorkKey: key))
                XCTFail("非法来源作品键不应发请求")
            } catch { XCTAssertEqual(error as? ExternalSourceError, .workNotFound) }
        }
        do {
            _ = try await provider.resolveMedia(track: SourceTrackRef(work: reference, rawTrackKey: "post:1/audio:main"))
            XCTFail("不匹配的曲目键不能解析")
        } catch { XCTAssertEqual(error as? ExternalSourceError, .mediaNotFound) }
        XCTAssertTrue(fixture.requests.isEmpty)
        let missingAudio = Self.detailHTML.replacingOccurrences(of: Self.mediaURL, with: "")
        XCTAssertThrowsError(try JapaneseAsmrPageParser.parseDetail(html: missingAudio,
                                                                  pageURL: URL(string: "https://japaneseasmr.com/151342/")!))
        let externalMedia = Self.detailHTML.replacingOccurrences(of: Self.mediaURL, with: "https://unrelated.example.test/file.m3u8")
        XCTAssertThrowsError(try JapaneseAsmrPageParser.parseDetail(html: externalMedia,
                                                                  pageURL: URL(string: "https://japaneseasmr.com/151342/")!))
        let invalidChapter = Self.detailHTML.replacingOccurrences(of: "data-value=\"313\"", with: "data-value=\"NaN\"")
        XCTAssertThrowsError(try JapaneseAsmrPageParser.parseDetail(html: invalidChapter,
                                                                  pageURL: URL(string: "https://japaneseasmr.com/151342/")!))
    }

    func testCategoriesSortOrdersTimeRangesAndCategoryPagination() async throws {
        let categoryListingHTML = Self.listingHTML(
            page: 1,
            totalPages: 3,
            count: 14,
            paginationBaseURL: "https://japaneseasmr.com/category/rating/sfw/",
            paginationQuery: "?orderby=post_views&amp;order=desc&amp;date=month"
        )
        let (provider, fixture, session) = makeProvider(html: categoryListingHTML)
        defer { session.invalidateAndCancel(); JapaneseAsmrFixtureURLProtocol.remove(fixture) }
        let categories = try await provider.fetchCategories()
        XCTAssertEqual(categories.map(\.slug), [
            "tag/yuri-girls-love", "otokonoko", "futanari",
            "rating/r-15", "rating/maniax", "rating/extreme", "rating/sfw"
        ])
        let sfw = try XCTUnwrap(categories.first { $0.slug == "rating/sfw" })
        let page = try await provider.list(ExternalSourceListRequest(
            category: sfw, sortOrder: .mostViewed, sortTimeRange: .month, page: 1, pageSize: 14
        ))
        XCTAssertEqual(page.totalPages, 3)
        let firstURL = try XCTUnwrap(fixture.requests.compactMap(\.url).first {
            URLComponents(url: $0, resolvingAgainstBaseURL: false)?.path == "/category/rating/sfw/"
        })
        let query = URLComponents(url: firstURL, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertTrue(query.contains(URLQueryItem(name: "orderby", value: "post_views")))
        XCTAssertTrue(query.contains(URLQueryItem(name: "order", value: "desc")))
        XCTAssertTrue(query.contains(URLQueryItem(name: "date", value: "month")))

        let yuri = try XCTUnwrap(categories.first { $0.slug == "tag/yuri-girls-love" })
        _ = try await provider.list(ExternalSourceListRequest(
            category: yuri, sortOrder: .mostCommented, sortTimeRange: .twoWeeks, page: 2, pageSize: 14
        ))
        let secondURL = try XCTUnwrap(fixture.requests.compactMap(\.url).first {
            URLComponents(url: $0, resolvingAgainstBaseURL: false)?.path == "/tag/yuri-girls-love/page/2/"
        })
        let secondQuery = URLComponents(url: secondURL, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertTrue(secondQuery.contains(URLQueryItem(name: "orderby", value: "comment_count")))
        XCTAssertTrue(secondQuery.contains(URLQueryItem(name: "date", value: "2_weeks")))

        do {
            _ = try await provider.list(ExternalSourceListRequest(
                category: sfw, sortOrder: .mostViewed, sortTimeRange: .week, page: 1, pageSize: 14
            ))
            XCTFail("观看榜不应接受仅评论榜支持的 week 时间范围")
        } catch {
            XCTAssertEqual(error as? ExternalSourceError, .unsupportedFilter)
        }

        let archiveListingHTML = Self.listingHTML(
            page: 1,
            totalPages: 4,
            count: 14,
            datetime: "2025-11-08",
            dateLabel: "November 8",
            paginationBaseURL: "https://japaneseasmr.com/date/2025/11/",
            paginationQuery: "?orderby=post_views&amp;order=desc"
        )
        fixture.set(html: archiveListingHTML)
        let nov2025 = try XCTUnwrap(ExternalSourceArchiveMonth(year: 2025, month: 11))
        let archivePage = try await provider.list(ExternalSourceListRequest(
            sortOrder: .mostViewed, archiveMonth: nov2025, page: 1, pageSize: 14
        ))
        XCTAssertEqual(archivePage.totalPages, 4)
        let archiveURL = try XCTUnwrap(fixture.requests.compactMap(\.url).first {
            URLComponents(url: $0, resolvingAgainstBaseURL: false)?.path == "/date/2025/11/"
        })
        let archiveQuery = URLComponents(url: archiveURL, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertTrue(archiveQuery.contains(URLQueryItem(name: "orderby", value: "post_views")))
        XCTAssertFalse(archiveQuery.contains { $0.name == "date" })
    }

    func testEnrichWorksMergesDLsiteCatalogAndEnrichTracksParsesHLSDurationWithReferer() async throws {
        let (provider, fixture, session) = makeProvider(html: Self.listHTML)
        defer { session.invalidateAndCancel(); JapaneseAsmrFixtureURLProtocol.remove(fixture) }
        fixture.setPath("/maniax/product/info/ajax", body: """
        {"RJ01726738":{"price":880,"rate_average_2dp":4.8,"rate_count":120,"dl_count":500,"regist_date":"2026-10-01 00:00:00"}}
        """, contentType: "application/json")
        fixture.setPath("/maniax/api/=/product.json", body: """
        [{"workno":"RJ01726738","work_name":"Rich Work","maker_name":"RichCircle",
          "age_category_string":"general","regist_date":"2026-10-01 00:00:00",
          "creaters":{"voice_by":[{"name":"RichCV"}]},
          "genres":[{"name":"ASMR"},{"name":"治愈"}]}]
        """, contentType: "application/json")
        fixture.setPath("/RJ01726738.m3u8", body: """
        #EXTM3U
        #EXT-X-TARGETDURATION:10
        #EXTINF:10.5,
        seg0.ts
        #EXTINF:20.25,
        seg1.ts
        #EXT-X-ENDLIST
        """, contentType: "application/vnd.apple.mpegurl")

        let page = try await provider.browse(page: 1, pageSize: 20)
        let enriched = await provider.enrichWorks(page.items)
        let first = try XCTUnwrap(enriched.first)
        XCTAssertEqual(first.title, "Rich Work")
        XCTAssertEqual(first.externalMetadata?.circleName, "RichCircle")
        XCTAssertEqual(first.externalMetadata?.voiceActors, ["RichCV"])
        XCTAssertEqual(first.externalMetadata?.genres, ["ASMR", "治愈"])
        XCTAssertEqual(first.externalMetadata?.rating, 4.8)
        XCTAssertEqual(first.externalMetadata?.ageRating, "general")

        fixture.setPath("/151342/", body: Self.detailHTML)
        let ref = SourceWorkRef(descriptor: provider.descriptor, rawWorkKey: "post:151342")
        let initialTracks = try await provider.fetchTracks(ref: ref)
        XCTAssertEqual(initialTracks.first?.fileExtension, "aac")

        let enrichedTracks = await provider.enrichTracks(initialTracks, ref: ref)
        let dur = try XCTUnwrap(enrichedTracks.first?.duration)
        XCTAssertEqual(dur, 30.75, accuracy: 0.01)
        let m3u8Request = try XCTUnwrap(fixture.requests.last { $0.url?.path == "/RJ01726738.m3u8" })
        XCTAssertEqual(m3u8Request.value(forHTTPHeaderField: "Referer"), "https://japaneseasmr.com/")
        XCTAssertEqual(m3u8Request.value(forHTTPHeaderField: "User-Agent"), ExternalSourceRequestFactory.userAgent)
    }

    private func makeProvider(html: String, status: Int = 200, headers: [String: String] = [:],
                              verificationSession: JapaneseAsmrVerificationSession? = nil)
        -> (JapaneseAsmrSourceProvider, JapaneseAsmrFixture, URLSession) {
        let fixture = JapaneseAsmrFixture(html: html, status: status, headers: headers)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [JapaneseAsmrFixtureURLProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Neiro-Japanese-Fixture": fixture.id]
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        let session = URLSession(configuration: configuration)
        JapaneseAsmrFixtureURLProtocol.install(fixture)
        return (JapaneseAsmrSourceProvider(session: session, verificationSession: verificationSession), fixture, session)
    }

    private static let sourceCoverURL = "https://pic.weeabo0.xyz/RJ01726738_img_main.jpg"
    private static let coverURL = "https://img.dlsite.jp/modpub/images2/work/doujin/RJ01727000/RJ01726738_img_main.jpg"
    private static let mediaURL = "https://v.weeab0o.xyz/RJ01726738.m3u8"
    private static let challengeHTML = """
    <html><head><title>Just a moment...</title></head><body>
    <script>window._cf_chl_opt = {}; var source = '/cdn-cgi/challenge-platform/h/g/orchestrate/chl_page/v1';</script>
    </body></html>
    """

    // 保留 2026-10-09 公开列表/151342/详情的结构，省去广告、推荐文本和长作品名。
    private static var listHTML: String { listingHTML(page: 1, totalPages: 1, count: 1) }

    private static func listingHTML(
        page: Int,
        totalPages: Int,
        count: Int,
        datetime: String = "2026-10-08",
        dateLabel: String = "October 8",
        paginationBaseURL: String = "https://japaneseasmr.com/",
        paginationQuery: String = ""
    ) -> String {
        let cards = (0..<count).map { offset in
            let postID = 151342 + (page - 1) * 14 + offset
            return """
    <li class="site-archive-post post-\(postID)">
    <div><p class="entry-tagline"><time datetime="\(datetime)" pubdate>\(dateLabel)</time>
    <a href="https://japaneseasmr.com/category/raro/">RaRo</a><a href="https://japaneseasmr.com/category/rating/sfw/">SFW</a></p>
    <h2 class="entry-title"><a href="https://japaneseasmr.com/\(postID)/">癒しのお泊り &amp; 耳かき</a></h2>
    <p><img class="lazy" src="data:image/svg+xml,placeholder" data-src="\(sourceCoverURL)">[RJ01726738]</p></div></li>
    """
        }.joined()
        return """
    <body><ul class="site-archive-posts">\(cards)</ul>
    <nav class="navigation pagination"><span class="page-numbers current">\(page)</span>
    <a class="page-numbers" href="\(paginationBaseURL)\(paginationQuery)">1</a>
    <a class="page-numbers" href="\(paginationBaseURL)page/\(totalPages)/\(paginationQuery)">\(totalPages)</a></nav>
    <script>var advertising = '<li class="site-archive-post">not a work</li>';</script></body>
    """
    }

    private static let detailHTML = """
    <body><p class="entry-tagline"><time datetime="2026-10-08" pubdate>October 8</time></p>
    <h1 class="page-title">癒しのお泊り &amp; 耳かき</h1><div class="entry-content">
    <!--
    DLSITE JP TAGS = ASMR,癒し,耳かき,ASMR
    -->
    <div class="cleanPlayer"><video title="RJ01726738" descr="本編" poster="\(sourceCoverURL)">
    <source src="\(mediaURL)"></video><table id="plyr-chapter-playlist">
    <tr><td><a data-value="0">第一章</a></td></tr><tr><td><a data-value="313">第二章</a></td></tr></table></div>
    <audio id="audio" src="\(mediaURL)" controls></audio>
    <table id="basic-chapter-playlist">
    <tr><td><a data-value="0">00:00:00</a></td><td><a data-track-title="第一章" data-value="0">第一章</a></td></tr>
    <tr><td><a data-value="313">00:05:13</a></td><td><a data-track-title="第二章" data-value="313">第二章</a></td></tr></table>
    <p>Last update: 2026/10/09</p></div><p class="post-meta post-tags"><a rel="tag">ear cleaning</a></p>
    <div class="related"><img src="https://pic.weeabo0.xyz/RJ00000001_img_main.jpg"></div></body>
    """
}

private final class JapaneseAsmrFixture: @unchecked Sendable {
    let id = UUID().uuidString
    private let lock = NSLock()
    private var html: String
    private var status: Int
    private var headers: [String: String]
    private var paths: [String: (String, Int, [String: String], String)] = [:]
    private var recorded: [URLRequest] = []
    var requests: [URLRequest] { lock.withLock { recorded } }

    init(html: String, status: Int, headers: [String: String]) {
        self.html = html; self.status = status; self.headers = headers
    }
    func set(html: String, status: Int = 200, headers: [String: String] = [:]) {
        lock.withLock { self.html = html; self.status = status; self.headers = headers }
    }
    func setPath(_ path: String, body: String, status: Int = 200,
                 headers: [String: String] = [:], contentType: String = "text/html; charset=utf-8") {
        lock.withLock { paths[path] = (body, status, headers, contentType) }
    }
    func response(for request: URLRequest) -> (String, Int, [String: String], String) {
        lock.withLock {
            recorded.append(request)
            if let url = request.url,
               let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.path,
               let override = paths[path] {
                return override
            }
            return (html, status, headers, "text/html; charset=utf-8")
        }
    }
}

private final class JapaneseAsmrFixtureURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var fixtures: [String: JapaneseAsmrFixture] = [:]
    static func install(_ fixture: JapaneseAsmrFixture) { lock.withLock { fixtures[fixture.id] = fixture } }
    static func remove(_ fixture: JapaneseAsmrFixture) { lock.withLock { _ = fixtures.removeValue(forKey: fixture.id) } }
    override class func canInit(with request: URLRequest) -> Bool {
        request.value(forHTTPHeaderField: "X-Neiro-Japanese-Fixture") != nil
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let token = request.value(forHTTPHeaderField: "X-Neiro-Japanese-Fixture"),
              let fixture = Self.lock.withLock({ Self.fixtures[token] }), let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable)); return
        }
        let (html, status, headers, contentType) = fixture.response(for: request)
        let data = Data(html.utf8)
        let fields = ["Content-Type": contentType, "Content-Length": String(data.count)]
            .merging(headers) { _, new in new }
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                            headerFields: fields) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse)); return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
