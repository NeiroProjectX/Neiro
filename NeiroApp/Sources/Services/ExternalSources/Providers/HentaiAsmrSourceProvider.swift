import Foundation

// MARK: - 线上协议

/// WP REST `/wp-json/wp/v2/posts` 的单篇响应，只声明实际用到的字段。
/// 对测试可见：标签解析依赖 `wp:term` 的真实形状，需要直接驱动这段解码。
struct HentaiAsmrPost: Decodable {
    let id: Int
    let slug: String?
    let link: String?
    let date: String?
    let title: RenderedTitle?
    let embedded: Embedded?

    enum CodingKeys: String, CodingKey {
        case id, slug, link, date, title
        case embedded = "_embedded"
    }

    struct RenderedTitle: Decodable {
        let rendered: String?
    }

    /// `_embedded` 只按需读取 `wp:featuredmedia` 与 `wp:term`。
    /// 实测 `_embedded.author` 返回的是 `rest_user_invalid_id` 错误对象而不是用户对象，
    /// 不声明该键即可让本适配器与它无关。
    struct Embedded: Decodable {
        let featuredMedia: [Media]?
        let terms: [[Term]]?

        enum CodingKeys: String, CodingKey {
            case featuredMedia = "wp:featuredmedia"
            case terms = "wp:term"
        }

        struct Media: Decodable {
            let sourceURL: String?

            enum CodingKeys: String, CodingKey {
                case sourceURL = "source_url"
            }
        }

        /// 词条按分类法分组返回，组内可能为空数组。
        struct Term: Decodable {
            let taxonomy: String?
            let name: String?
        }
    }

    /// 非核心字段逐个容错：主题或插件改动不该让整页检索失败。
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        slug = (try? c.decodeIfPresent(String.self, forKey: .slug)) ?? nil
        link = (try? c.decodeIfPresent(String.self, forKey: .link)) ?? nil
        date = (try? c.decodeIfPresent(String.self, forKey: .date)) ?? nil
        title = (try? c.decodeIfPresent(RenderedTitle.self, forKey: .title)) ?? nil
        embedded = (try? c.decodeIfPresent(Embedded.self, forKey: .embedded)) ?? nil
    }

    var renderedTitle: String { title?.rendered ?? "" }

    /// 固定链接 `/{slug}.html`；非 HTTPS 不作为详情页地址。
    var pageURL: URL? {
        guard let link, let url = URL(string: link), url.scheme?.lowercased() == "https" else { return nil }
        return url
    }

    /// `featured_media = 0` 时该数组缺失或为空；相对占位路径没有 host，同样不作为封面地址。
    var coverURL: URL? {
        guard let raw = embedded?.featuredMedia?.first?.sourceURL,
              let url = URL(string: raw), url.host != nil else { return nil }
        return url
    }

    /// 标签名：`post_tag` 与 `category` 两族词条合并去重，保持站点给出的顺序。
    /// 词条 ID 本身对用户没有意义，因此只取名称；空数组表示站点未标注。
    var tagNames: [String] {
        let grouped = embedded?.terms ?? []
        var seen = Set<String>()
        var names: [String] = []
        for group in grouped {
            for term in group {
                guard let taxonomy = term.taxonomy,
                      taxonomy == "post_tag" || taxonomy == "category",
                      let name = term.name?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !name.isEmpty, seen.insert(name).inserted else { continue }
                names.append(name)
            }
        }
        return names
    }

    /// DLsite 封面：本站作品本身就是 DL 作品，`_img_main` 为 560×420，
    /// 比站点特色图（400×283，且带站名水印）更清晰，因此优先使用。
    /// 目录名是番号向上取整到千位；无法解析番号时返回 nil。
    func dlSiteCoverURL(catalogRJ: String?) -> URL? {
        guard let rj = catalogRJ,
              rj.hasPrefix("RJ"),
              rj.count == 10,
              let digits = Int(rj.dropFirst(2)) else { return nil }
        let rounded = ((digits + 999) / 1000) * 1000
        var components = URLComponents()
        components.scheme = "https"
        components.host = "img.dlsite.jp"
        components.path = "/modpub/images2/work/doujin/RJ\(String(format: "%08d", rounded))/\(rj)_img_main.jpg"
        return components.url
    }
}

// MARK: - 标题清理

/// WP 的 `title.rendered` 保留原始标签与实体；这里只做去标签、解实体与空白折叠，
/// 不引入 HTML 解析，因为站点标题里的标记是例外而不是常态。
private enum HentaiAsmrHTMLText {
    /// 常见命名实体；未列出的按 `&#123;` / `&#x1F;` 数值实体处理，都不匹配就原样保留。
    private static let namedEntities: [String: Character] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ",
        "hellip": "…", "mdash": "—", "ndash": "–",
        "lsquo": "‘", "rsquo": "’", "ldquo": "“", "rdquo": "”"
    ]

    /// 去标签、解实体并折叠空白；标题里既没有 `<` 也没有 `&` 时只折叠空白。
    static func plainTitle(_ raw: String) -> String {
        collapsed(raw.contains("<") || raw.contains("&") ? stripped(ofMarkup: raw) : raw)
    }

    /// 单趟扫描：标签整体丢弃，实体就地解码；未闭合的 `<` 之后不再输出，不猜结构。
    private static func stripped(ofMarkup raw: String) -> String {
        var output = ""
        output.reserveCapacity(raw.count)
        var index = raw.startIndex
        while index < raw.endIndex {
            let character = raw[index]
            if character == "<" {
                guard let close = raw[index...].firstIndex(of: ">") else { break }
                index = raw.index(after: close)
            } else if character == "&", let entity = entity(at: index, in: raw) {
                output.append(entity.character)
                index = entity.end
            } else {
                output.append(character)
                index = raw.index(after: index)
            }
        }
        return output
    }

    private static func collapsed(_ raw: String) -> String {
        raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// 只在前 16 个字符内找 `;`，避免标题里大量 `&` 时反复扫描整串。
    private static func entity(at start: String.Index, in text: String) -> (character: Character, end: String.Index)? {
        let bodyStart = text.index(after: start)
        let limit = text.index(bodyStart, offsetBy: 16, limitedBy: text.endIndex) ?? text.endIndex
        guard let semicolon = text[bodyStart..<limit].firstIndex(of: ";") else { return nil }
        let body = text[bodyStart..<semicolon]
        let decoded: Character?
        if body.hasPrefix("#") {
            let digits = body.dropFirst()
            let value = digits.hasPrefix("x") || digits.hasPrefix("X")
                ? UInt32(digits.dropFirst(), radix: 16)
                : UInt32(digits, radix: 10)
            decoded = value.flatMap { Unicode.Scalar($0) }.map { Character($0) }
        } else {
            decoded = namedEntities[String(body)]
        }
        guard let character = decoded else { return nil }
        return (character, text.index(after: semicolon))
    }
}

// MARK: - Provider

/// hentaiasmr.moe 适配器：WordPress REST 提供检索与单篇，媒体为本站 CDN 的渐进式 MP3。
/// 媒体地址无签名也不过期，因此缓存轨道发现结果；Cloudflare 验证后的请求使用临时站点会话。
final class HentaiAsmrSourceProvider: ExternalSourceProvider {
    let descriptor: ExternalSourceDescriptor

    private let session: URLSession
    private let redirectDelegate = HentaiAsmrRedirectDelegate()
    private let makeRequest: @Sendable (URL, String, String?) async throws -> URLRequest
    /// 轨道发现的会话内缓存：同一作品只发现一次。
    private let trackCache = HentaiAsmrTrackCache()

    /// WP REST 列表端点；检索、单篇重取与详情页地址查询都走它。
    private static let postsPath = "/wp-json/wp/v2/posts"
    /// 分轨媒体主机；轨道地址一律由模板重建。
    private static let mediaBaseURL = URL(string: "https://cdn.hentaiasmr.moe")!
    /// 探测上限：实测每篇 1～9 轨，40 足够覆盖且不会无限试探。
    private static let probeLimit = 40
    /// 连续两次 404 即认定轨号已到头；服务错误不能用来判断音频缺失。
    private static let probeMissTolerance = 2
    /// WordPress REST 的单页上限。
    private static let maximumPageSize = 100
    private static let workKeyPrefix = "post:"
    private static let trackKeySeparator = "/track:"

    init(session: URLSession? = nil, verificationSession: HentaiAsmrVerificationSession? = nil) {
        var capabilities = SourceCapabilities.readOnlyExternal
        capabilities.supportsAudioEffects = true
        capabilities.requiresPerPlaybackMediaResolution = true
        capabilities.requiresCustomMediaHeaders = true
        self.descriptor = ExternalSourceDescriptor(
            providerID: ExternalSourceID.hentaiAsmrProvider,
            instanceID: ExternalSourceID.hentaiAsmrInstance,
            displayName: ExternalSourceID.displayName(for: ExternalSourceID.hentaiAsmr),
            badgeName: ExternalSourceID.badgeName(for: ExternalSourceID.hentaiAsmr),
            baseURL: URL(string: "https://hentaiasmr.moe")!,
            capabilities: capabilities
        )
        self.session = session ?? ExternalSourceRequestFactory.makeSession()
        let usesSharedVerification = session == nil
        self.makeRequest = { url, method, accept in
            if let verificationSession {
                return try await verificationSession.request(for: url, method: method, accept: accept)
            }
            if usesSharedVerification {
                return try await HentaiAsmrVerificationSession.shared.request(
                    for: url, method: method, accept: accept)
            }
            return try HentaiAsmrVerificationSession.anonymousRequest(
                for: url, method: method, accept: accept)
        }
    }

    // MARK: 浏览与搜索

    /// 无关键词时展示最新发布的作品；分页与排序都交由站点执行。
    func browse(page: Int, pageSize: Int) async throws -> ExternalSourcePage<Work> {
        try await requestWorkPage(query: [
            URLQueryItem(name: "orderby", value: "date"),
            URLQueryItem(name: "order", value: "desc")
        ], page: page, pageSize: pageSize)
    }

    /// 关键字检索：番号走 `?slug=` 精确命中，自由文本才走 `?search=`。
    /// 站点装了 ElasticPress，`?search=` 是相关性排序，拿它查番号会带出无关作品。
    func search(keyword: String, page: Int, pageSize: Int) async throws -> ExternalSourcePage<Work> {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return ExternalSourcePage(items: [], page: max(page, 1),
                                      pageSize: max(pageSize, 1), totalCount: 0)
        }
        let filter: URLQueryItem
        if let slug = ExternalRJPattern.slug(from: trimmed) {
            filter = URLQueryItem(name: "slug", value: slug)
        } else {
            filter = URLQueryItem(name: "search", value: trimmed)
        }
        return try await requestWorkPage(query: [filter], page: page, pageSize: pageSize)
    }

    // MARK: 详情

    /// 单篇重取：`post:{id}` 用 `?include=` 精确取，键本身是番号时改用 `?slug=`；
    /// 两者都是精确过滤，`?search=` 因相关性排序不可用于重取。
    func fetchWork(ref: SourceWorkRef) async throws -> Work {
        var query: [URLQueryItem] = []
        if let postID = Self.postID(from: ref.rawWorkKey) {
            query.append(URLQueryItem(name: "include", value: String(postID)))
        } else if let slug = ExternalRJPattern.slug(from: ref.rawWorkKey) {
            query.append(URLQueryItem(name: "slug", value: slug))
        } else {
            throw ExternalSourceError.workNotFound
        }
        query.append(URLQueryItem(name: "_embed", value: "1"))
        let (posts, _) = try await requestPosts(query: query)
        guard let post = posts.first else { throw ExternalSourceError.workNotFound }
        var work = try makeWork(from: post)
        // 详情页按番号补一次商品元数据，保留列表已有的站点标签与发布日期。
        work.externalMetadata = await dlSiteMetadata(forCatalogRJ: work.sourceMount?.catalogRJ,
                                                     existingMetadata: work.externalMetadata)
        return work
    }

    // MARK: DLsite 元数据

    /// 按番号取一次 DLsite 商品元数据，并与列表已有元数据合并。
    /// ajax 端点返回以番号为键的对象，且无需 Cookie；只映射实测存在的字段。
    /// 增强失败保留已有元数据，不影响作品详情。
    private func dlSiteMetadata(forCatalogRJ catalogRJ: String?,
                                existingMetadata: ExternalWorkMetadata?) async -> ExternalWorkMetadata? {
        guard let rj = catalogRJ, rj.hasPrefix("RJ"), rj.count == 10 else {
            return existingMetadata
        }
        var components = URLComponents()
        components.scheme = "https"
        components.host = "www.dlsite.com"
        components.path = "/maniax/product/info/ajax"
        components.queryItems = [URLQueryItem(name: "product_id", value: rj)]
        guard let url = components.url,
              let request = try? ExternalSourceRequestFactory.makeGET(url, accept: "application/json"),
              let (data, response) = try? await AppNetworkSessions.shared.current(session).data(for: request),
              let status = ExternalHTTPValidator.statusCode(response), (200..<300).contains(status),
              data.count <= ExternalHTTPValidator.maximumBodyBytes,
              let envelope = try? JSONDecoder().decode([String: DLsiteProductInfo].self, from: data),
              let info = envelope[rj] else {
            return existingMetadata
        }

        let metadata = ExternalWorkMetadata(
            price: info.price,
            officialPrice: info.officialPrice,
            isOnSale: info.isSale ?? false,
            discountRate: info.discountRate,
            rating: info.rateAverage2dp ?? info.rateAverage,
            ratingCount: info.rateCount,
            salesCount: info.dlCount,
            releaseDate: info.registDate,
            publishedDate: existingMetadata?.publishedDate,
            genres: existingMetadata?.genres ?? []
        )
        return metadata.hasContent ? metadata : nil
    }

    // MARK: 文件树
    /// 一部作品一条轨道：轨数无法从 slug 或 post id 推导，只能发现。
    /// 轨道键 `post:{id}/track:{n}` 的 `n` 与模板 URL 的 `n` 一一对应。
    func fetchTracks(ref: SourceWorkRef) async throws -> [TrackNode] {
        guard let postID = Self.postID(from: ref.rawWorkKey) else { throw ExternalSourceError.mediaNotFound }
        let candidates = try await trackCandidates(postID: postID)
        guard !candidates.isEmpty else { throw ExternalSourceError.mediaNotFound }
        return try candidates.map { candidate in
            let rawTrackKey = Self.trackKey(postID: postID, index: candidate.index)
            return try TrackNode(
                type: .audio,
                title: "Track \(candidate.index)",
                hash: rawTrackKey,
                mediaStreamUrl: candidate.url.absoluteString,
                size: nil,
                duration: nil,
                children: nil,
                sourceTrackMount: SourceTrackMount(rawTrackKey: rawTrackKey)
            )
        }
    }

    // MARK: 媒体解析

    /// 轨道地址优先使用发现阶段记录的真实 URL：整轨变体的地址无法由模板重建。
    /// 缓存未命中时退回分轨模板，两者由同一轨号对齐。
    func resolveMedia(track: SourceTrackRef) async throws -> ResolvedExternalMedia {
        guard let parsed = Self.parseTrackKey(track.rawTrackKey) else {
            throw ExternalSourceError.mediaNotFound
        }
        let discovered = await trackCache.candidates(for: parsed.postID)?
            .first { $0.index == parsed.index }?
            .url
        guard let url = discovered ?? Self.trackURL(postID: parsed.postID, index: parsed.index) else {
            throw ExternalSourceError.mediaNotFound
        }
        let mediaRequest = try await makeRequest(url, "GET", nil)
        var headers = ["Referer": descriptor.baseURL.absoluteString + "/"]
        if let cookie = mediaRequest.value(forHTTPHeaderField: "Cookie") {
            headers["Cookie"] = cookie
        }
        return ResolvedExternalMedia(
            url: url,
            headers: headers,
            userAgent: mediaRequest.value(forHTTPHeaderField: "User-Agent")
                ?? ExternalSourceRequestFactory.userAgent,
            kind: .progressiveAudio,
            supportsByteRangeCache: false,
            supportsAudioEffects: true,
            expiresAt: nil
        )
    }

    // MARK: 内部

    /// 轨道发现的固定顺序：详情页正则 → 详情页 JSON-LD → 模板探测。
    /// 详情页的播放器配置由前端 JS 注入，静态 HTML 常常没有 MP3 列表，所以第三步是常态而非异常路径。
    private func trackCandidates(postID: Int) async throws -> [HentaiAsmrTrackCandidate] {
        if let cached = await trackCache.candidates(for: postID) { return cached }
        var candidates = try await pageCandidates(postID: postID)
        if candidates.isEmpty {
            candidates = try await probeCandidates(postID: postID)
        }
        // 空结果不写缓存，避免把瞬时失败固化成「该作品没有音频」。
        if !candidates.isEmpty {
            await trackCache.store(candidates, for: postID)
        }
        return candidates
    }

    /// 详情页解析是可选增强：REST 取 `link` 或页面取回失败都回落到探测，因为分轨模板不依赖页面；
    /// 真的没有音频时 `fetchTracks` 仍会抛 `mediaNotFound`，不会把失败伪装成空成功。
    private func pageCandidates(postID: Int) async throws -> [HentaiAsmrTrackCandidate] {
        let query = [URLQueryItem(name: "include", value: String(postID))]
        let posts: [HentaiAsmrPost]
        do {
            let result = try await requestPosts(query: query)
            posts = result.posts
        } catch let error as ExternalSourceError {
            if case .browserVerificationRequired = error { throw error }
            // 刻意在探测之前收敛：REST 取不到 `link` 只是拿不到详情页，分轨模板并不依赖它。
            return []
        } catch {
            return []
        }
        guard let pageURL = posts.first?.pageURL else { return [] }
        let html: String?
        do {
            html = try await pageText(at: pageURL)
        } catch let error as ExternalSourceError {
            if case .browserVerificationRequired = error { throw error }
            return []
        } catch {
            return []
        }
        guard let html else { return [] }
        let trackURLs = HentaiAsmrPageParser.parseTrackURLs(html: html, postID: postID)
        // 分轨模板正则比 JSON-LD 更可信：两者都有结果时只用正则结果。
        let urls = trackURLs.isEmpty ? HentaiAsmrPageParser.parseJSONLDContentURLs(html: html) : trackURLs
        return Self.candidates(from: urls, postID: postID)
    }

    /// 详情页文本是可选增强；普通 4xx/5xx 回落到探测，浏览器验证要求向上层传播。
    private func pageText(at url: URL) async throws -> String? {
        let request = try await makeRequest(url, "GET", "text/html")
        let (data, response) = try await AppNetworkSessions.shared.current(session)
            .data(for: request, delegate: redirectDelegate)
        if CloudflareBrowserChallenge.isRequired(response: response) {
            throw ExternalSourceError.browserVerificationRequired(sourcePageURL: url)
        }
        guard let status = ExternalHTTPValidator.statusCode(response), (200..<300).contains(status) else {
            try ExternalHTTPValidator.validate(response)
            return nil
        }
        let html = try ExternalHTTPValidator.decodeText(data)
        if CloudflareBrowserChallenge.isRequired(response: response, html: html) {
            throw ExternalSourceError.browserVerificationRequired(sourcePageURL: url)
        }
        return html
    }

    /// 模板探测：`n` 从 1 开始（1-based），只接受 200/206，连续两次 404 即停止。
    /// 缺失文件返回 `text/html` 的 404，所以存在性只能按状态码判定，绝不能看 Content-Type。
    private func probeCandidates(postID: Int) async throws -> [HentaiAsmrTrackCandidate] {
        var candidates: [HentaiAsmrTrackCandidate] = []
        var misses = 0
        for index in 1...Self.probeLimit {
            guard let url = Self.trackURL(postID: postID, index: index) else { break }
            let request = try await makeRequest(url, "HEAD", nil)
            let (data, response) = try await AppNetworkSessions.shared.current(session)
                .data(for: request, delegate: redirectDelegate)
            if CloudflareBrowserChallenge.isRequired(response: response) {
                throw ExternalSourceError.browserVerificationRequired(sourcePageURL: descriptor.baseURL)
            }
            if let html = String(data: data, encoding: .utf8),
               CloudflareBrowserChallenge.isRequired(response: response, html: html) {
                throw ExternalSourceError.browserVerificationRequired(sourcePageURL: descriptor.baseURL)
            }
            guard let status = ExternalHTTPValidator.statusCode(response) else {
                throw ExternalSourceError.invalidResponse
            }
            if status == 405 || status == 501 {
                // 部分 CDN 禁用 HEAD；用有界 Range GET 只取首字节确认文件存在。
                var rangeRequest = try await makeRequest(url, "GET", nil)
                rangeRequest.setValue("bytes=0-0", forHTTPHeaderField: "Range")
                let (rangeData, rangeResponse) = try await AppNetworkSessions.shared.current(session)
                    .data(for: rangeRequest, delegate: redirectDelegate)
                if CloudflareBrowserChallenge.isRequired(response: rangeResponse)
                    || (String(data: rangeData, encoding: .utf8)
                        .map { CloudflareBrowserChallenge.isRequired(response: rangeResponse, html: $0) } ?? false) {
                    throw ExternalSourceError.browserVerificationRequired(sourcePageURL: descriptor.baseURL)
                }
                guard let rangeStatus = ExternalHTTPValidator.statusCode(rangeResponse) else {
                    throw ExternalSourceError.invalidResponse
                }
                switch rangeStatus {
                case 200, 206:
                    misses = 0
                    candidates.append(HentaiAsmrTrackCandidate(index: index, url: url))
                case 404:
                    misses += 1
                    if misses >= Self.probeMissTolerance { return candidates }
                default:
                    try ExternalHTTPValidator.validate(rangeResponse)
                    throw ExternalSourceError.invalidResponse
                }
                continue
            }
            switch status {
            case 200, 206:
                misses = 0
                candidates.append(HentaiAsmrTrackCandidate(index: index, url: url))
            case 404:
                misses += 1
                if misses >= Self.probeMissTolerance { return candidates }
            default:
                // 任何不完整发现都必须失败，避免把限流或服务故障造成的半份列表缓存。
                try ExternalHTTPValidator.validate(response)
                throw ExternalSourceError.invalidResponse
            }
        }
        return candidates
    }

    /// 浏览与搜索共用分页参数、嵌入元数据和作品映射。
    private func requestWorkPage(query: [URLQueryItem], page: Int,
                                 pageSize: Int) async throws -> ExternalSourcePage<Work> {
        guard page > 0, (1...Self.maximumPageSize).contains(pageSize) else {
            throw ExternalSourceError.invalidResponse
        }
        let pagination = [
            URLQueryItem(name: "page", value: String(page)),
            URLQueryItem(name: "per_page", value: String(pageSize)),
            URLQueryItem(name: "_embed", value: "1")
        ]
        let (posts, total) = try await requestPosts(query: pagination + query)
        guard let total, total >= posts.count else {
            throw ExternalSourceError.malformedResponse(endpoint: Self.postsPath, field: "X-WP-Total")
        }
        return ExternalSourcePage(items: try posts.map { try makeWork(from: $0) },
                                  page: page, pageSize: pageSize, totalCount: total)
    }

    /// 单作品查询不依赖总量；分页列表必须有真实的 `X-WP-Total`。
    private func requestPosts(query: [URLQueryItem]) async throws -> (posts: [HentaiAsmrPost], total: Int?) {
        guard var components = URLComponents(url: descriptor.baseURL, resolvingAgainstBaseURL: false) else {
            throw ExternalSourceError.invalidResponse
        }
        components.path = Self.postsPath
        components.queryItems = query
        guard let url = components.url else { throw ExternalSourceError.invalidResponse }

        let request = try await makeRequest(url, "GET", "application/json")
        let (data, response) = try await AppNetworkSessions.shared.current(session)
            .data(for: request, delegate: redirectDelegate)
        if CloudflareBrowserChallenge.isRequired(response: response) {
            throw ExternalSourceError.browserVerificationRequired(sourcePageURL: descriptor.baseURL)
        }
        if let html = String(data: data, encoding: .utf8),
           CloudflareBrowserChallenge.isRequired(response: response, html: html) {
            throw ExternalSourceError.browserVerificationRequired(sourcePageURL: descriptor.baseURL)
        }
        try ExternalHTTPValidator.validate(response, expectedContentTypePrefix: "application/json")
        try ExternalHTTPValidator.validateBodySize(data)

        let posts: [HentaiAsmrPost]
        do {
            posts = try JSONDecoder().decode([HentaiAsmrPost].self, from: data)
        } catch {
            throw ExternalSourceError.invalidResponse
        }
        let total = ExternalHTTPValidator.header(response, name: "X-WP-Total").flatMap { Int($0) }
        return (posts, total)
    }

    /// 封面优先用 DLsite 的清晰版本（560×420），站点特色图仅作兜底（400×283）。
    private func makeWork(from post: HentaiAsmrPost) throws -> Work {
        let title = HentaiAsmrHTMLText.plainTitle(post.renderedTitle)
        let rj = Self.catalogRJ(fromSlug: post.slug)
        let cover = post.dlSiteCoverURL(catalogRJ: rj) ?? post.coverURL
        var work = try Work(
            id: 0,
            title: title,
            sourceId: rj,
            sourceType: nil,
            sourceUrl: nil,
            duration: nil,
            otherLanguageEditions: nil,
            sourceMount: SourceMountIdentity(
                providerID: descriptor.providerID,
                instanceID: descriptor.instanceID,
                rawWorkKey: Self.workKey(postID: post.id),
                catalogRJ: rj,
                sourcePageURL: post.pageURL,
                coverURL: cover,
                displayTitle: title.isEmpty ? nil : title,
                sourceBadge: descriptor.badgeName
            )
        )
        // WP date 是来源发布日期，不能冒充 DLsite 商品发售日期。
        let date = post.date?.trimmingCharacters(in: .whitespacesAndNewlines)
        let metadata = ExternalWorkMetadata(publishedDate: date?.isEmpty == false ? date : nil,
                                            genres: post.tagNames)
        work.externalMetadata = metadata.hasContent ? metadata : nil
        return work
    }

    /// WP 对重复 slug 会追加 `-2` 之类后缀，因此先按严格形式判定，再退化为提取首个番号。
    private static func catalogRJ(fromSlug slug: String?) -> String? {
        guard let slug, !slug.isEmpty else { return nil }
        return ExternalRJPattern.normalized(slug) ?? ExternalRJPattern.firstMatch(in: slug)
    }

    /// 页面发现的 URL 未必与模板同形（例如整轨变体），无法反推轨号时按出现顺序补号。
    /// 发现的 URL 会原样保留并用于播放，因此轨号只需在本作品内唯一即可。
    private static func candidates(from urls: [URL], postID: Int) -> [HentaiAsmrTrackCandidate] {
        var candidates: [HentaiAsmrTrackCandidate] = []
        var used = Set<Int>()
        var nextIndex = 1
        for url in urls {
            if let index = templateIndex(of: url, postID: postID) {
                guard used.insert(index).inserted else { continue }
                candidates.append(HentaiAsmrTrackCandidate(index: index, url: url))
                continue
            }
            while used.contains(nextIndex) { nextIndex += 1 }
            used.insert(nextIndex)
            candidates.append(HentaiAsmrTrackCandidate(index: nextIndex, url: url))
            nextIndex += 1
        }
        return candidates.sorted { $0.index < $1.index }
    }

    /// 从 URL 反解模板轨号；形状不符或轨号非正时返回 nil。
    private static func templateIndex(of url: URL, postID: Int) -> Int? {
        let components = url.pathComponents
        guard url.scheme?.lowercased() == "https",
              url.host?.lowercased() == mediaBaseURL.host?.lowercased(),
              components.count == 4, components[1] == "mf", components[2] == String(postID) else { return nil }
        let file = components[3]
        guard file.hasSuffix(".mp3"), let index = Int(file.dropLast(4)), index > 0 else { return nil }
        return index
    }

    /// 分轨模板 `https://cdn.hentaiasmr.moe/mf/{postID}/{n}.mp3`，`n` 为 1-based。
    /// 整轨变体 `merge/RJ{code}.mp3` 只有部分作品存在（缺失返回 404），也无法在轨道键里表达，因此不纳入。
    private static func trackURL(postID: Int, index: Int) -> URL? {
        let url = mediaBaseURL.appendingPathComponent("mf/\(postID)/\(index).mp3")
        return url.scheme?.lowercased() == "https" ? url : nil
    }

    /// `post:{id}` 的解析；格式不符返回 nil，由调用方转为明确错误。
    private static func postID(from rawWorkKey: String) -> Int? {
        guard rawWorkKey.hasPrefix(workKeyPrefix) else { return nil }
        return Int(rawWorkKey.dropFirst(workKeyPrefix.count))
    }

    /// 轨道键 `post:{id}/track:{n}` 的反解；`n` 为 1-based。
    private static func parseTrackKey(_ rawTrackKey: String) -> (postID: Int, index: Int)? {
        guard let separator = rawTrackKey.range(of: trackKeySeparator, options: .backwards),
              let workID = postID(from: String(rawTrackKey[..<separator.lowerBound])),
              let index = Int(rawTrackKey[separator.upperBound...]), index > 0 else { return nil }
        return (workID, index)
    }

    private static func workKey(postID: Int) -> String { "\(workKeyPrefix)\(postID)" }

    private static func trackKey(postID: Int, index: Int) -> String {
        "\(workKey(postID: postID))\(trackKeySeparator)\(index)"
    }
}

// MARK: - DLsite 商品信息

/// DLsite ajax 返回的单个商品字段；只声明界面会用到的键，其余忽略。
/// 键名经实测核对：该响应**不含** `maker_name`，社团只能从商品页取，故此处不声明。
private struct DLsiteProductInfo: Decodable {
    let price: Int?
    let officialPrice: Int?
    let isSale: Bool?
    let discountRate: Int?
    let dlCount: Int?
    let rateAverage: Double?
    let rateAverage2dp: Double?
    let rateCount: Int?
    let registDate: String?

    enum CodingKeys: String, CodingKey {
        case price
        case officialPrice = "official_price"
        case isSale = "is_sale"
        case discountRate = "discount_rate"
        case dlCount = "dl_count"
        case rateAverage = "rate_average"
        case rateAverage2dp = "rate_average_2dp"
        case rateCount = "rate_count"
        case registDate = "regist_date"
    }
}

// MARK: - 轨道缓存

/// 已发现的轨道：轨号与页面或探测给出的媒体地址。
private struct HentaiAsmrTrackCandidate: Sendable, Equatable {
    let index: Int
    let url: URL
}

/// 轨道发现的会话内缓存：同一作品只发现一次，避免重复探测。
/// 上限 50 条并按插入顺序淘汰，长会话不会无限增长。
private actor HentaiAsmrTrackCache {
    private static let capacity = 50
    private var storage: [Int: [HentaiAsmrTrackCandidate]] = [:]
    private var insertionOrder: [Int] = []

    func candidates(for postID: Int) -> [HentaiAsmrTrackCandidate]? { storage[postID] }

    func store(_ candidates: [HentaiAsmrTrackCandidate], for postID: Int) {
        if storage.updateValue(candidates, forKey: postID) == nil {
            insertionOrder.append(postID)
            while insertionOrder.count > Self.capacity {
                let oldest = insertionOrder.removeFirst()
                storage[oldest] = nil
            }
        }
    }
}
