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

    /// 过滤混在音频流里的 `[Video]` / `[Vodeo]` 视频帖子，仅保留纯音频作品。
    var isVideoPost: Bool {
        if tagNames.contains(where: { $0.caseInsensitiveCompare("video") == .orderedSame }) {
            return true
        }
        let plain = HentaiAsmrHTMLText.plainTitle(renderedTitle)
        return plain.range(of: #"^\s*\[v[io]deo\]"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// DLsite 封面：直接复用共享 `ExternalDLsiteArtwork`，同时兼容 6 位与 8 位 RJ 番号（如 `RJ168039`）。
    func dlSiteCoverURL(catalogRJ: String?) -> URL? {
        ExternalDLsiteArtwork.coverURL(catalogRJ: catalogRJ)
    }
}

// MARK: - 标题清理

/// WP 的 `title.rendered` 保留原始标签与实体；这里只做去标签、解实体与空白折叠，
/// 不引入 HTML 解析，因为站点标题里的标记是例外而不是常态。
enum HentaiAsmrHTMLText {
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

    /// 清理站点标题开头的 `RJxxxxxx - ` 或 `[RJxxxxxx]` / `【RJxxxxxx】` 编号前缀；若剥离后为空则回退原文。
    static func stripRJPrefix(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let range = trimmed.range(
            of: #"^(?:[\[\(【]\s*RJ\d{6,8}\s*[\]\)】](?:\s*[-–—:：]+)?|RJ\d{6,8}\s*[-–—:：]+)\s*"#,
            options: [.regularExpression, .caseInsensitive]
        ) else {
            return trimmed
        }
        let stripped = String(trimmed[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        return stripped.isEmpty ? trimmed : stripped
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
    var requiresListMetadataEnrichment: Bool { true }
    var supportsBatchMetadataEnrichment: Bool { true }

    private let session: URLSession
    private let redirectDelegate = HentaiAsmrRedirectDelegate()
    private let makeRequest: @Sendable (URL, String, String?) async throws -> URLRequest
    private let usesSharedVerification: Bool
    /// 轨道发现的会话内缓存：同一作品只发现一次。
    private let trackCache = HentaiAsmrTrackCache()
    private let filterCache = HentaiAsmrFilterCache()
    private let dlsiteClient: ExternalDLsiteMetadataClient

    /// WP REST 列表端点；检索、单篇重取与详情页地址查询都走它。
    private static let postsPath = "/wp-json/wp/v2/posts"
    private static let tagsPath = "/wp-json/wp/v2/tags"
    private static let categoriesPath = "/wp-json/wp/v2/categories"
    /// 分轨媒体主机；轨道地址一律由模板重建。
    private static let mediaBaseURL = URL(string: "https://cdn.hentaiasmr.moe")!
    /// 探测上限：实测每篇 1～9 轨，40 足够覆盖且不会无限试探。
    private static let probeLimit = 40
    /// 连续两次 404 即认定轨号已到头；服务错误不能用来判断音频缺失。
    private static let probeMissTolerance = 2
    /// WordPress REST 的单页上限。
    private static let maximumPageSize = 100
    private static let headerSliceBytes = 32_768
    private static let maximumEmbeddedChapterTagBytes = 262_144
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
        let resolvedSession = session ?? ExternalSourceRequestFactory.makeSession()
        self.session = resolvedSession
        self.dlsiteClient = session == nil
            ? ExternalDLsiteMetadataClient.shared
            : ExternalDLsiteMetadataClient(session: resolvedSession)
        let usesSharedVerification = session == nil && verificationSession == nil
        self.usesSharedVerification = usesSharedVerification
        let usesSharedStorage = session == nil
        self.makeRequest = { url, method, accept in
            if let verificationSession {
                return try await verificationSession.request(for: url, method: method, accept: accept)
            }
            if usesSharedStorage {
                return try await HentaiAsmrVerificationSession.shared.request(
                    for: url, method: method, accept: accept)
            }
            return try HentaiAsmrVerificationSession.anonymousRequest(
                for: url, method: method, accept: accept)
        }
    }

    // MARK: - 浏览与搜索

    func list(_ request: ExternalSourceListRequest) async throws -> ExternalSourcePage<Work> {
        guard request.page > 0, (1...Self.maximumPageSize).contains(request.pageSize),
              request.directory == nil else {
            throw ExternalSourceError.invalidResponse
        }
        guard request.category == nil, request.entity == nil else {
            throw ExternalSourceError.unsupportedFilter
        }
        let supportedSorts: Set<ExternalSourceSortOrder> = [.latest, .longest, .mostViewed, .random]
        guard supportedSorts.contains(request.sortOrder) else {
            throw ExternalSourceError.unsupportedFilter
        }
        let trimmed = request.keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedTag = request.tagQuery?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedTag.isEmpty {
            return try await requestTagHTMLPage(tag: trimmedTag, sortOrder: request.sortOrder,
                                                direction: request.sortDirection,
                                                page: request.page, pageSize: request.pageSize)
        }
        if !trimmed.isEmpty {
            return try await requestSearchHTMLPage(keyword: trimmed, sortOrder: request.sortOrder,
                                                   direction: request.sortDirection,
                                                   page: request.page, pageSize: request.pageSize)
        }
        let exclusions = await resolveVideoExclusions()
        if request.sortOrder == .latest {
            var query = [
                URLQueryItem(name: "orderby", value: "date"),
                URLQueryItem(name: "order", value: request.sortDirection == .asc ? "asc" : "desc")
            ]
            query.append(contentsOf: exclusions.queryItems)
            return try await requestWorkPage(query: query, page: request.page, pageSize: request.pageSize)
        }
        return try await requestFilteredHTMLPage(sortOrder: request.sortOrder,
                                                 direction: request.sortDirection,
                                                 page: request.page,
                                                 pageSize: request.pageSize,
                                                 exclusions: exclusions)
    }

    /// 无关键词时展示最新发布的作品；分页与排序都交由站点执行。
    func browse(page: Int, pageSize: Int) async throws -> ExternalSourcePage<Work> {
        try await requestWorkPage(query: [
            URLQueryItem(name: "orderby", value: "date"),
            URLQueryItem(name: "order", value: "desc")
        ], page: page, pageSize: pageSize)
    }

    /// 关键字检索直接请求前端搜索页 `/?s=...`，规避 WP REST ElasticPress 搜索超时或无响应问题。
    func search(keyword: String, page: Int, pageSize: Int) async throws -> ExternalSourcePage<Work> {
        try await requestSearchHTMLPage(keyword: keyword, sortOrder: .latest,
                                        direction: .desc, page: page, pageSize: pageSize)
    }

    private func requestSearchHTMLPage(keyword: String,
                                       sortOrder: ExternalSourceSortOrder,
                                       direction: ExternalSourceSortDirection,
                                       page: Int,
                                       pageSize: Int) async throws -> ExternalSourcePage<Work> {
        guard page > 0, (1...Self.maximumPageSize).contains(pageSize) else {
            throw ExternalSourceError.invalidResponse
        }
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return ExternalSourcePage(items: [], page: max(page, 1),
                                      pageSize: max(pageSize, 1), totalCount: 0)
        }
        let normalizedRJ = ExternalRJPattern.normalized(trimmed)
        if let slug = ExternalRJPattern.slug(from: trimmed) {
            do {
                let exactPage = try await requestWorkPage(
                    query: [URLQueryItem(name: "slug", value: slug)],
                    page: page,
                    pageSize: pageSize
                )
                if !exactPage.items.isEmpty {
                    return exactPage
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as ExternalSourceError {
                switch error {
                case .browserVerificationRequired, .blockedByProtection, .rateLimited:
                    throw error
                case .remoteApplicationError(let code, _) where code == 451 || code >= 500:
                    throw error
                default:
                    // 未配置或无 slug 精确匹配时（含单元测试夹具）继续走 HTML 搜索兜底。
                    break
                }
            } catch let urlError as URLError where urlError.code == .resourceUnavailable {
                // 测试环境未 mock `/wp-json/wp/v2/posts` 时回落到 `/?s=...` HTML 路径。
            }
        }
        let searchTerm = normalizedRJ ?? trimmed
        guard var components = URLComponents(url: descriptor.baseURL, resolvingAgainstBaseURL: false) else {
            throw ExternalSourceError.invalidResponse
        }
        components.path = page > 1 ? "/page/\(page)" : "/"
        var queryItems = [URLQueryItem(name: "s", value: searchTerm)]
        if let filterValue = Self.filterQueryValue(for: sortOrder) {
            queryItems.append(URLQueryItem(name: "filter", value: filterValue))
        }
        components.queryItems = queryItems
        guard let url = components.url, let html = try await pageText(at: url) else {
            throw ExternalSourceError.invalidResponse
        }
        return try buildHTMLListingPage(from: html, page: page,
                                        reverseItems: direction == .asc && sortOrder != .random,
                                        exactRJ: normalizedRJ)
    }

    private func requestTagHTMLPage(tag: String,
                                    sortOrder: ExternalSourceSortOrder,
                                    direction: ExternalSourceSortDirection,
                                    page: Int,
                                    pageSize: Int) async throws -> ExternalSourcePage<Work> {
        guard page > 0, (1...Self.maximumPageSize).contains(pageSize) else {
            throw ExternalSourceError.invalidResponse
        }
        let slug = Self.tagSlug(from: tag)
        if !slug.isEmpty,
           var components = URLComponents(url: descriptor.baseURL, resolvingAgainstBaseURL: false) {
            components.path = page > 1 ? "/tag/\(slug)/page/\(page)" : "/tag/\(slug)"
            if let filterValue = Self.filterQueryValue(for: sortOrder) {
                components.queryItems = [URLQueryItem(name: "filter", value: filterValue)]
            }
            if let url = components.url {
                do {
                    if let html = try await pageText(at: url) {
                        let parsed = try HentaiAsmrPageParser.parseListing(html: html, requestedPage: page)
                        if !(page == 1 && parsed.works.isEmpty) {
                            return try buildHTMLListingPage(from: parsed, page: page,
                                                            reverseItems: direction == .asc && sortOrder != .random)
                        }
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch let error as ExternalSourceError {
                    switch error {
                    case .browserVerificationRequired:
                        throw error
                    case .workNotFound:
                        break
                    default:
                        throw error
                    }
                }
            }
        }
        return try await requestSearchHTMLPage(keyword: tag, sortOrder: sortOrder,
                                               direction: direction, page: page, pageSize: pageSize)
    }

    private func buildHTMLListingPage(from html: String,
                                      page: Int,
                                      reverseItems: Bool,
                                      exactRJ: String? = nil) throws -> ExternalSourcePage<Work> {
        let parsed = try HentaiAsmrPageParser.parseListing(html: html, requestedPage: page)
        return try buildHTMLListingPage(from: parsed, page: page, reverseItems: reverseItems, exactRJ: exactRJ)
    }

    private func buildHTMLListingPage(from parsed: HentaiAsmrParsedListingPage,
                                      page: Int,
                                      reverseItems: Bool,
                                      exactRJ: String? = nil) throws -> ExternalSourcePage<Work> {
        if parsed.works.isEmpty {
            return ExternalSourcePage(items: [], page: page, pageSize: HentaiAsmrPageParser.htmlPageSize, totalCount: 0)
        }
        let audioCards = parsed.works.filter { !$0.isVideoPost }
        if let exactRJ {
            let exactMatches = audioCards.filter {
                $0.catalogRJ?.caseInsensitiveCompare(exactRJ) == .orderedSame
            }
            if !exactMatches.isEmpty {
                let ordered = reverseItems ? Array(exactMatches.reversed()) : exactMatches
                let items = try ordered.map { try makeWork(from: $0) }
                return ExternalSourcePage(
                    items: items,
                    page: page,
                    pageSize: HentaiAsmrPageParser.htmlPageSize,
                    totalCount: items.count
                )
            }
        }
        let orderedCards = reverseItems ? Array(audioCards.reversed()) : audioCards
        let items = try orderedCards.map { try makeWork(from: $0) }
        return ExternalSourcePage(
            items: items,
            page: page,
            pageSize: HentaiAsmrPageParser.htmlPageSize,
            totalPages: parsed.totalPages
        )
    }

    func invalidateDirectoryCache() async {
        await trackCache.invalidateAll()
        await filterCache.invalidateAll()
        if dlsiteClient !== ExternalDLsiteMetadataClient.shared {
            await dlsiteClient.invalidateCache()
        }
    }

    // MARK: - 详情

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
        let work = try makeWork(from: post)
        return await enrichSingleWork(work)
    }

    func enrichCatalogBatchMetrics(_ works: [Work]) async -> [Work] {
        let rjs = catalogRJs(in: works)
        guard !rjs.isEmpty else { return works }
        var ajaxMap: [String: ExternalDLsiteProduct] = [:]
        for start in stride(from: 0, to: rjs.count, by: 100) {
            let chunk = Array(rjs[start..<min(start + 100, rjs.count)])
            if let fetched = try? await dlsiteClient.products(for: chunk) {
                for (k, v) in fetched { ajaxMap[k] = v }
            }
        }
        guard !ajaxMap.isEmpty else { return works }
        return works.map { work in
            guard let rj = work.sourceMount?.catalogRJ, let ajax = ajaxMap[rj] else { return work }
            return mergeDLsiteMetadata(
                into: work,
                ajax: ajax,
                rich: nil,
                deferEnrichmentCompletion: false,
                marksCatalogEnriched: false
            )
        }
    }

    func enrichWorks(_ works: [Work]) async -> [Work] {
        let rjs = catalogRJs(in: works)
        guard !rjs.isEmpty else { return works }

        let ajaxMap = (try? await dlsiteClient.products(for: Array(rjs.prefix(100)))) ?? [:]
        let richMap = await fetchRichProducts(for: rjs, allowHTMLFallback: false)
        let isCooldownActive = await dlsiteClient.isCooldownActive
        return works.map { work in
            guard let rj = work.sourceMount?.catalogRJ else { return work }
            return mergeDLsiteMetadata(
                into: work,
                ajax: ajaxMap[rj],
                rich: richMap[rj],
                deferEnrichmentCompletion: (richMap[rj] == nil || (ajaxMap[rj] == nil && richMap[rj]?.needsMetricsSupplement == true)) && isCooldownActive
            )
        }
    }

    private func catalogRJs(in works: [Work]) -> [String] {
        Array(Set(works.compactMap { work -> String? in
            guard let rj = work.sourceMount?.catalogRJ,
                  ExternalRJPattern.normalized(rj) == rj,
                  Int(rj.dropFirst(2)) != nil else { return nil }
            return rj
        })).sorted()
    }

    private func enrichSingleWork(_ work: Work) async -> Work {
        guard let rj = work.sourceMount?.catalogRJ,
              ExternalRJPattern.normalized(rj) == rj,
              Int(rj.dropFirst(2)) != nil else {
            return work
        }
        async let ajaxTask = try? dlsiteClient.products(for: [rj])
        async let richTask = try? dlsiteClient.richProduct(for: rj)
        let ajax = (await ajaxTask)?[rj]
        let rich = await richTask
        return mergeDLsiteMetadata(into: work, ajax: ajax, rich: rich)
    }

    private func fetchRichProducts(for rjs: [String], allowHTMLFallback: Bool = false) async -> [String: ExternalDLsiteRichProduct] {
        await withTaskGroup(of: (String, ExternalDLsiteRichProduct?).self) { group in
            var iterator = rjs.makeIterator()
            for _ in 0..<3 {
                if let rj = iterator.next() {
                    group.addTask { [dlsiteClient] in
                        let rich = try? await dlsiteClient.richProduct(for: rj, allowHTMLFallback: allowHTMLFallback)
                        return (rj, rich)
                    }
                }
            }
            var result: [String: ExternalDLsiteRichProduct] = [:]
            for await (rj, rich) in group {
                if let rich { result[rj] = rich }
                if let next = iterator.next() {
                    group.addTask { [dlsiteClient] in
                        let rich = try? await dlsiteClient.richProduct(for: next, allowHTMLFallback: allowHTMLFallback)
                        return (next, rich)
                    }
                }
            }
            return result
        }
    }

    private func mergeDLsiteMetadata(into work: Work,
                                     ajax: ExternalDLsiteProduct?,
                                     rich: ExternalDLsiteRichProduct?,
                                     deferEnrichmentCompletion: Bool = false,
                                     marksCatalogEnriched: Bool = true) -> Work {
        let existing = work.externalMetadata
        let resolvedTitle = rich?.normalizedTitle ?? ajax?.name ?? work.title
        let localizedGenres = (rich?.genreNames.isEmpty == false) ? (rich?.genreNames ?? []) : (existing?.genres ?? [])
        let hasEnrichment: Bool
        if !marksCatalogEnriched {
            hasEnrichment = existing?.hasCatalogEnrichment == true
        } else if deferEnrichmentCompletion {
            hasEnrichment = (rich != nil && (ajax != nil || rich?.needsMetricsSupplement != true))
                || existing?.hasCatalogEnrichment == true
        } else {
            hasEnrichment = ajax != nil || rich != nil || existing?.hasCatalogEnrichment == true
        }
        let merged = ExternalWorkMetadata(
            price: ajax?.price ?? rich?.price ?? existing?.price,
            officialPrice: ajax?.officialPrice ?? rich?.officialPrice ?? existing?.officialPrice,
            isOnSale: ajax?.isSale ?? rich?.isSale ?? existing?.isOnSale ?? false,
            discountRate: ajax?.discountRate ?? rich?.discountRate ?? existing?.discountRate,
            rating: ajax?.rateAverage2dp ?? ajax?.rateAverage ?? rich?.rateAverage2dp ?? rich?.rateAverage ?? existing?.rating,
            ratingCount: ajax?.rateCount ?? rich?.rateCount ?? existing?.ratingCount,
            reviewCount: ajax?.reviewCount ?? rich?.reviewCount ?? existing?.reviewCount,
            salesCount: ajax?.dlCount ?? rich?.dlCount ?? existing?.salesCount,
            releaseDate: ajax?.registDate ?? rich?.registDate ?? existing?.releaseDate,
            publishedDate: existing?.publishedDate,
            updatedDate: existing?.updatedDate,
            sourceModifiedAt: existing?.sourceModifiedAt,
            genres: localizedGenres,
            audioChapters: existing?.audioChapters ?? [],
            categories: existing?.categories ?? [],
            creators: existing?.creators ?? [],
            circleName: rich?.normalizedCircleName ?? existing?.circleName,
            voiceActors: (rich?.voiceActorNames.isEmpty == false) ? (rich?.voiceActorNames ?? []) : (existing?.voiceActors ?? []),
            ageRating: rich?.normalizedAgeRating ?? existing?.ageRating,
            totalDurationSeconds: existing?.totalDurationSeconds,
            hasCatalogEnrichment: hasEnrichment
        )
        let mount = work.sourceMount.map {
            SourceMountIdentity(
                providerID: $0.providerID,
                instanceID: $0.instanceID,
                rawWorkKey: $0.rawWorkKey,
                catalogRJ: $0.catalogRJ,
                sourcePageURL: $0.sourcePageURL,
                coverURL: $0.coverURL,
                displayTitle: resolvedTitle.isEmpty ? $0.displayTitle : resolvedTitle,
                sourceBadge: $0.sourceBadge
            )
        }
        guard var updated = try? Work(
            id: work.id,
            title: resolvedTitle,
            sourceId: work.sourceId,
            sourceType: work.sourceType,
            sourceUrl: work.sourceUrl,
            duration: work.duration.map(Double.init),
            otherLanguageEditions: work.otherLanguageEditions,
            circleName: merged.circleName ?? work.circleName,
            sourceMount: mount
        ) else {
            var copy = work
            copy.externalMetadata = merged.hasContent ? merged : nil
            return copy
        }
        updated.isSourceDirectory = work.isSourceDirectory
        updated.externalMetadata = merged.hasContent ? merged : nil
        return updated
    }

    // MARK: - 文件树
    /// 轨数无法从 slug 或 post id 推导，按发现结果生成分轨列表。
    /// 轨道键 `post:{id}/track:{n}` 的 `n` 与模板 URL 的 `n` 一一对应。
    func fetchTracks(ref: SourceWorkRef) async throws -> [TrackNode] {
        guard let postID = Self.postID(from: ref.rawWorkKey) else { throw ExternalSourceError.mediaNotFound }
        let candidates = try await trackCandidates(postID: postID)
        guard !candidates.isEmpty else { throw ExternalSourceError.mediaNotFound }
        return try candidates.map { candidate in
            let rawTrackKey = Self.trackKey(postID: postID, index: candidate.index)
            let ext = candidate.url.pathExtension.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let safeExt = ext.isEmpty ? "mp3" : ext
            return try TrackNode(
                type: .audio,
                title: "Track \(candidate.index).\(safeExt)",
                hash: rawTrackKey,
                mediaStreamUrl: candidate.url.absoluteString,
                size: candidate.size,
                duration: candidate.duration,
                children: nil,
                sourceTrackMount: SourceTrackMount(rawTrackKey: rawTrackKey)
            )
        }
    }

    func enrichTracks(_ tracks: [TrackNode], ref: SourceWorkRef) async -> [TrackNode] {
        guard !tracks.isEmpty else { return tracks }
        let singleTrack = tracks.count == 1
        let postID = Self.postID(from: ref.rawWorkKey)
        return await withTaskGroup(of: (Int, TrackNode, [ExternalAudioChapter]).self) { group in
            var indexed = Array(tracks.enumerated()).makeIterator()
            for _ in 0..<4 {
                if let pair = indexed.next() {
                    group.addTask {
                        let (node, chapters) = await self.probeTrackMetrics(
                            for: pair.element,
                            extractEmbeddedChapters: singleTrack
                        )
                        return (pair.offset, node, chapters)
                    }
                }
            }
            var updated = tracks
            var foundChapters: [ExternalAudioChapter] = []
            for await (offset, node, chapters) in group {
                updated[offset] = node
                if foundChapters.isEmpty, !chapters.isEmpty {
                    foundChapters = chapters
                }
                if let next = indexed.next() {
                    group.addTask {
                        let (node, chapters) = await self.probeTrackMetrics(
                            for: next.element,
                            extractEmbeddedChapters: singleTrack
                        )
                        return (next.offset, node, chapters)
                    }
                }
            }
            if let postID, !foundChapters.isEmpty {
                await trackCache.storeEmbeddedChapters(foundChapters, for: postID)
            }
            return updated
        }
    }

    func embeddedAudioChapters(for ref: SourceWorkRef) async -> [ExternalAudioChapter] {
        guard let postID = Self.postID(from: ref.rawWorkKey) else { return [] }
        return await trackCache.embeddedChapters(for: postID) ?? []
    }

    private func probeTrackMetrics(for node: TrackNode,
                                   extractEmbeddedChapters: Bool) async -> (TrackNode, [ExternalAudioChapter]) {
        guard node.isAudio,
              let rawURL = node.mediaStreamUrl,
              let url = URL(string: rawURL),
              (node.size == nil || node.duration == nil || extractEmbeddedChapters) else {
            return (node, [])
        }
        var size = node.size
        var duration = node.duration
        var embeddedChapters: [ExternalAudioChapter] = []
        if duration == nil || extractEmbeddedChapters {
            if let sliced = await fetchRangeBytes(at: url, lower: 0, upper: Self.headerSliceBytes - 1),
               !sliced.data.isEmpty {
                size = size ?? sliced.totalBytes
                if size == nil {
                    size = await fetchContentLength(at: url)
                }
                let id3End = MP3HeaderDurationParser.id3v2TagEndOffset(in: sliced.data)
                if extractEmbeddedChapters, let id3End {
                    var fullTagData = sliced.data
                    if id3End > sliced.data.count,
                       id3End <= Self.maximumEmbeddedChapterTagBytes,
                       let tagTail = await fetchRangeBytes(at: url, lower: sliced.data.count, upper: id3End - 1) {
                        fullTagData.append(tagTail.data)
                    }
                    if fullTagData.count >= id3End {
                        let rawKey = node.sourceTrackMount?.rawTrackKey ?? node.hash
                        embeddedChapters = MP3HeaderDurationParser.parseID3Chapters(from: fullTagData).map {
                            ExternalAudioChapter(title: $0.title, startTime: $0.startTime, rawTrackKey: rawKey)
                        }
                    }
                }
                if duration == nil {
                    if let direct = MP3HeaderDurationParser.estimateDuration(
                        from: sliced.data,
                        sliceOffset: 0,
                        totalFileBytes: size
                    ) {
                        duration = direct
                    } else if let id3End,
                              id3End >= sliced.data.count,
                              id3End < 2_000_000,
                              let afterID3 = await fetchRangeBytes(at: url, lower: id3End, upper: id3End + 16_383) {
                        size = size ?? afterID3.totalBytes
                        duration = MP3HeaderDurationParser.estimateDuration(
                            from: afterID3.data,
                            sliceOffset: id3End,
                            totalFileBytes: size
                        )
                    }
                }
            }
        }
        if size == nil {
            size = await fetchContentLength(at: url)
        }
        if size == node.size && duration == node.duration { return (node, embeddedChapters) }
        let updatedNode = (try? TrackNode(
            type: node.type,
            title: node.title,
            hash: node.hash,
            work: node.work,
            workTitle: node.workTitle,
            mediaStreamUrl: node.mediaStreamUrl,
            mediaDownloadUrl: node.mediaDownloadUrl,
            size: size,
            duration: duration,
            children: node.children,
            sourceTrackMount: node.sourceTrackMount,
            sourceModifiedAt: node.sourceModifiedAt
        )) ?? node
        return (updatedNode, embeddedChapters)
    }

    /// 为 CDN 音轨探测统一补齐源站 `Referer`，避免仅传 Cookie 仍被防盗链拒绝或剥离长度头。
    private func makeMediaProbeRequest(url: URL, method: String) async -> URLRequest? {
        guard var request = try? await makeRequest(url, method, nil) else { return nil }
        request.setValue(descriptor.baseURL.absoluteString + "/", forHTTPHeaderField: "Referer")
        return request
    }

    private func fetchContentLength(at url: URL) async -> Int? {
        if let request = await makeMediaProbeRequest(url: url, method: "HEAD"),
           let (_, response) = try? await AppNetworkSessions.shared.current(session)
            .data(for: request, delegate: redirectDelegate),
           let status = ExternalHTTPValidator.statusCode(response),
           (200..<300).contains(status),
           response.expectedContentLength > 0,
           response.expectedContentLength <= Int64(Int.max) {
            return Int(response.expectedContentLength)
        }
        if let (_, totalBytes) = await fetchRangeBytes(at: url, lower: 0, upper: 0) {
            return totalBytes
        }
        return nil
    }

    private func fetchRangeBytes(at url: URL, lower: Int, upper: Int) async -> (data: Data, totalBytes: Int?)? {
        guard lower >= 0, upper >= lower,
              var request = await makeMediaProbeRequest(url: url, method: "GET") else {
            return nil
        }
        request.setValue("bytes=\(lower)-\(upper)", forHTTPHeaderField: "Range")
        guard let (bytes, response) = try? await AppNetworkSessions.shared.current(session)
                .bytes(for: request, delegate: redirectDelegate),
              let status = ExternalHTTPValidator.statusCode(response),
              status == 206 || (lower == 0 && status == 200) else {
            return nil
        }
        let totalBytes = Self.parseTotalBytes(fromContentRange: ExternalHTTPValidator.header(response, name: "Content-Range"))
            ?? (status == 200 ? Self.validContentLength(from: response) : nil)
        let maxBytes = (upper - lower + 1) + 1024
        var data = Data()
        do {
            for try await byte in bytes {
                guard data.count < maxBytes else { break }
                data.append(byte)
            }
        } catch {
            return data.isEmpty ? nil : (data, totalBytes)
        }
        return (data, totalBytes)
    }

    // MARK: - 媒体解析

    /// 轨道地址优先使用发现阶段记录的真实 URL：整轨变体的地址无法由模板重建。
    /// 缓存未命中时退回分轨模板，两者由同一轨号对齐。
    func resolveMedia(track: SourceTrackRef) async throws -> ResolvedExternalMedia {
        guard track.work.descriptor == descriptor,
              let parsed = Self.parseTrackKey(track.rawTrackKey),
              Self.postID(from: track.work.rawWorkKey) == parsed.postID else {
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

    // MARK: - 内部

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

    private func performOriginGET(url: URL, accept: String?) async throws -> (Data, URLResponse) {
        if usesSharedVerification,
           let preferredResult = try await HentaiAsmrVerificationSession.shared
               .performOriginGETIfPreferred(url: url, accept: accept) {
            if Self.isCloudflareChallengeResponse(preferredResult.0, preferredResult.1) {
                await HentaiAsmrVerificationSession.shared.invalidateWebKitFallback()
            }
            return preferredResult
        }
        let request = try await makeRequest(url, "GET", accept)
        let result = try await AppNetworkSessions.shared.current(session)
            .data(for: request, delegate: redirectDelegate)
        if usesSharedVerification,
           Self.isCloudflareChallengeResponse(result.0, result.1),
           let fallbackResult = try await HentaiAsmrVerificationSession.shared
               .performWebKitFallbackIfVerified(url: url, accept: accept) {
            if Self.isCloudflareChallengeResponse(fallbackResult.0, fallbackResult.1) {
                await HentaiAsmrVerificationSession.shared.invalidateWebKitFallback()
            }
            return fallbackResult
        }
        return result
    }

    private static func isCloudflareChallengeResponse(_ data: Data, _ response: URLResponse) -> Bool {
        if CloudflareBrowserChallenge.isRequired(response: response) { return true }
        guard let html = String(data: data, encoding: .utf8) else { return false }
        return CloudflareBrowserChallenge.isRequired(response: response, html: html)
    }

    /// 详情页文本是可选增强；普通 4xx/5xx 回落到探测，浏览器验证要求向上层传播。
    private func pageText(at url: URL) async throws -> String? {
        let (data, response) = try await performOriginGET(url: url, accept: "text/html")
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
    /// 缺失文件返回 `text/html` 的 404，存在性只能按状态码判定，不依赖 Content-Type。
    private func probeCandidates(postID: Int) async throws -> [HentaiAsmrTrackCandidate] {
        var candidates: [HentaiAsmrTrackCandidate] = []
        var misses = 0
        for index in 1...Self.probeLimit {
            guard let url = Self.trackURL(postID: postID, index: index) else { break }
            guard let request = await makeMediaProbeRequest(url: url, method: "HEAD") else {
                throw ExternalSourceError.invalidResponse
            }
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
                guard var rangeRequest = await makeMediaProbeRequest(url: url, method: "GET") else {
                    throw ExternalSourceError.invalidResponse
                }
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
                    let size = Self.parseTotalBytes(fromContentRange: ExternalHTTPValidator.header(rangeResponse, name: "Content-Range"))
                        ?? Self.validContentLength(from: rangeResponse)
                    candidates.append(HentaiAsmrTrackCandidate(index: index, url: url, size: size, duration: nil))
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
                candidates.append(
                    HentaiAsmrTrackCandidate(
                        index: index,
                        url: url,
                        size: Self.validContentLength(from: response),
                        duration: nil
                    )
                )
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

    // MARK: - 过滤与分页辅助

    private func resolveVideoExclusions() async -> VideoExclusionIDs {
        if let cached = await filterCache.videoExclusions() {
            return cached
        }
        async let tagResult: [Int]? = try? requestTaxonomyIDs(path: Self.tagsPath, slug: "video")
        async let categoryResult: [Int]? = try? requestTaxonomyIDs(path: Self.categoriesPath, slug: "video")
        let tags = await tagResult
        let categories = await categoryResult
        let exclusions = VideoExclusionIDs(tagIDs: tags ?? [], categoryIDs: categories ?? [])
        if tags != nil && categories != nil {
            await filterCache.storeVideoExclusions(exclusions)
        }
        return exclusions
    }

    private func requestTaxonomyIDs(path: String, slug: String) async throws -> [Int] {
        guard var components = URLComponents(url: descriptor.baseURL, resolvingAgainstBaseURL: false) else {
            return []
        }
        components.path = path
        components.queryItems = [URLQueryItem(name: "slug", value: slug)]
        guard let url = components.url else { return [] }

        let (data, response) = try await performOriginGET(url: url, accept: "application/json")
        if CloudflareBrowserChallenge.isRequired(response: response) {
            throw ExternalSourceError.browserVerificationRequired(sourcePageURL: descriptor.baseURL)
        }
        if let html = String(data: data, encoding: .utf8),
           CloudflareBrowserChallenge.isRequired(response: response, html: html) {
            throw ExternalSourceError.browserVerificationRequired(sourcePageURL: descriptor.baseURL)
        }
        try ExternalHTTPValidator.validate(response, expectedContentTypePrefix: "application/json")
        try ExternalHTTPValidator.validateBodySize(data)

        struct TaxonomyTerm: Decodable { let id: Int }
        guard let terms = try? JSONDecoder().decode([TaxonomyTerm].self, from: data) else {
            return []
        }
        return terms.map(\.id).filter { $0 > 0 }
    }

    private func requestFilteredHTMLPage(sortOrder: ExternalSourceSortOrder,
                                         direction: ExternalSourceSortDirection,
                                         page: Int,
                                         pageSize: Int,
                                         exclusions: VideoExclusionIDs) async throws -> ExternalSourcePage<Work> {
        let filterValue: String
        switch sortOrder {
        case .longest: filterValue = "longest"
        case .mostViewed: filterValue = "most-viewed"
        case .random: filterValue = "random"
        default: throw ExternalSourceError.unsupportedFilter
        }

        let effectiveDirection: ExternalSourceSortDirection = sortOrder == .random ? .desc : direction
        let anchorPage = try await fetchFilteredHTML(filterValue: filterValue, htmlPage: 1, useCache: sortOrder != .random)
        let totalPages = max(1, anchorPage.totalPages)
        if page > totalPages {
            return ExternalSourcePage(items: [], page: page, pageSize: pageSize, totalPages: totalPages)
        }

        let targetHTMLPage = effectiveDirection == .asc ? max(1, totalPages - page + 1) : page
        let parsed = targetHTMLPage == 1
            ? anchorPage
            : try await fetchFilteredHTML(filterValue: filterValue, htmlPage: targetHTMLPage, useCache: sortOrder != .random)

        let orderedIDs = effectiveDirection == .asc ? Array(parsed.postIDs.reversed()) : parsed.postIDs
        if orderedIDs.isEmpty {
            return ExternalSourcePage(items: [], page: page, pageSize: pageSize, totalPages: totalPages)
        }

        let limitedIDs = Array(orderedIDs.prefix(Self.maximumPageSize))
        let includeValue = limitedIDs.map(String.init).joined(separator: ",")
        var query = [
            URLQueryItem(name: "include", value: includeValue),
            URLQueryItem(name: "orderby", value: "include"),
            URLQueryItem(name: "per_page", value: String(limitedIDs.count)),
            URLQueryItem(name: "_embed", value: "1")
        ]
        query.append(contentsOf: exclusions.queryItems)
        let (posts, _) = try await requestPosts(query: query)
        let filtered = posts.filter { !$0.isVideoPost }
        let items = try filtered.map { try makeWork(from: $0) }
        return ExternalSourcePage(items: items, page: page, pageSize: pageSize, totalPages: totalPages)
    }

    private func fetchFilteredHTML(filterValue: String,
                                   htmlPage: Int,
                                   useCache: Bool) async throws -> HentaiAsmrFilteredHTMLPage {
        let cacheKey = "\(filterValue)#\(htmlPage)"
        if useCache, let cached = await filterCache.filteredHTML(for: cacheKey) {
            return cached
        }
        guard var components = URLComponents(url: descriptor.baseURL, resolvingAgainstBaseURL: false) else {
            throw ExternalSourceError.invalidResponse
        }
        components.path = htmlPage > 1 ? "/page/\(htmlPage)" : "/"
        components.queryItems = [URLQueryItem(name: "filter", value: filterValue)]
        guard let url = components.url, let html = try await pageText(at: url) else {
            throw ExternalSourceError.invalidResponse
        }
        let parsed = HentaiAsmrPageParser.parseFilteredList(html: html)
        let result = HentaiAsmrFilteredHTMLPage(postIDs: parsed.postIDs, totalPages: parsed.totalPages)
        if useCache && !result.postIDs.isEmpty {
            await filterCache.storeFilteredHTML(result, for: cacheKey)
        }
        return result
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
        let filtered = posts.filter { !$0.isVideoPost }
        return ExternalSourcePage(items: try filtered.map { try makeWork(from: $0) },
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

        let (data, response) = try await performOriginGET(url: url, accept: "application/json")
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
        let plainTitle = HentaiAsmrHTMLText.plainTitle(post.renderedTitle)
        let title = HentaiAsmrHTMLText.stripRJPrefix(plainTitle)
        let rj = Self.catalogRJ(fromSlug: post.slug)
            ?? ExternalRJPattern.firstMatch(in: plainTitle)
            ?? post.tagNames.lazy.compactMap(ExternalRJPattern.normalized).first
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

    private func makeWork(from card: HentaiAsmrParsedListingWork) throws -> Work {
        let cover = ExternalDLsiteArtwork.coverURL(catalogRJ: card.catalogRJ) ?? card.coverURL
        var work = try Work(
            id: 0,
            title: card.title,
            sourceId: card.catalogRJ,
            sourceType: nil,
            sourceUrl: nil,
            duration: card.durationSeconds.map(Double.init),
            otherLanguageEditions: nil,
            sourceMount: SourceMountIdentity(
                providerID: descriptor.providerID,
                instanceID: descriptor.instanceID,
                rawWorkKey: Self.workKey(postID: card.postID),
                catalogRJ: card.catalogRJ,
                sourcePageURL: card.pageURL,
                coverURL: cover,
                displayTitle: card.title.isEmpty ? nil : card.title,
                sourceBadge: descriptor.badgeName
            )
        )
        let metadata = ExternalWorkMetadata(totalDurationSeconds: card.durationSeconds)
        work.externalMetadata = metadata.hasContent ? metadata : nil
        return work
    }

    private static func filterQueryValue(for sortOrder: ExternalSourceSortOrder) -> String? {
        switch sortOrder {
        case .longest: return "longest"
        case .mostViewed: return "most-viewed"
        case .random: return "random"
        default: return nil
        }
    }

    private static func tagSlug(from tag: String) -> String {
        let parts = tag.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: "\\", with: "-")
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
        return parts.joined(separator: "-")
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
                candidates.append(HentaiAsmrTrackCandidate(index: index, url: url, size: nil, duration: nil))
                continue
            }
            while used.contains(nextIndex) { nextIndex += 1 }
            used.insert(nextIndex)
            candidates.append(HentaiAsmrTrackCandidate(index: nextIndex, url: url, size: nil, duration: nil))
            nextIndex += 1
        }
        return candidates.sorted { $0.index < $1.index }
    }

    private static func validContentLength(from response: URLResponse) -> Int? {
        guard response.expectedContentLength > 0,
              response.expectedContentLength <= Int64(Int.max) else { return nil }
        return Int(response.expectedContentLength)
    }

    private static func parseTotalBytes(fromContentRange header: String?) -> Int? {
        guard let header, let slash = header.lastIndex(of: "/") else { return nil }
        let suffix = header[header.index(after: slash)...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard let total = Int(suffix), total > 0 else { return nil }
        return total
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

// MARK: - 过滤与轨道缓存

private struct VideoExclusionIDs: Sendable {
    let tagIDs: [Int]
    let categoryIDs: [Int]

    var queryItems: [URLQueryItem] {
        var items: [URLQueryItem] = []
        if !tagIDs.isEmpty {
            items.append(URLQueryItem(name: "tags_exclude", value: tagIDs.map(String.init).joined(separator: ",")))
        }
        if !categoryIDs.isEmpty {
            items.append(URLQueryItem(name: "categories_exclude", value: categoryIDs.map(String.init).joined(separator: ",")))
        }
        return items
    }
}

private struct HentaiAsmrFilteredHTMLPage: Sendable {
    let postIDs: [Int]
    let totalPages: Int
}

private actor HentaiAsmrFilterCache {
    private var cachedExclusions: VideoExclusionIDs?
    private var htmlPages: [String: HentaiAsmrFilteredHTMLPage] = [:]

    func videoExclusions() -> VideoExclusionIDs? { cachedExclusions }

    func storeVideoExclusions(_ value: VideoExclusionIDs) {
        cachedExclusions = value
    }

    func filteredHTML(for key: String) -> HentaiAsmrFilteredHTMLPage? { htmlPages[key] }

    func storeFilteredHTML(_ page: HentaiAsmrFilteredHTMLPage, for key: String) {
        if htmlPages.count > 40 { htmlPages.removeAll() }
        htmlPages[key] = page
    }

    func invalidateAll() {
        cachedExclusions = nil
        htmlPages.removeAll()
    }
}

/// 已发现的轨道：轨号、媒体地址与可选预探测指标。
private struct HentaiAsmrTrackCandidate: Sendable, Equatable {
    let index: Int
    let url: URL
    let size: Int?
    let duration: Double?
}

/// 轨道发现的会话内缓存：同一作品只发现一次，避免重复探测。
/// 上限 50 条并按插入顺序淘汰，长会话不会无限增长。
private actor HentaiAsmrTrackCache {
    private static let capacity = 50
    private var storage: [Int: [HentaiAsmrTrackCandidate]] = [:]
    private var embeddedChaptersStorage: [Int: [ExternalAudioChapter]] = [:]
    private var insertionOrder: [Int] = []

    func candidates(for postID: Int) -> [HentaiAsmrTrackCandidate]? { storage[postID] }

    func embeddedChapters(for postID: Int) -> [ExternalAudioChapter]? { embeddedChaptersStorage[postID] }

    func store(_ candidates: [HentaiAsmrTrackCandidate], for postID: Int) {
        if storage.updateValue(candidates, forKey: postID) == nil {
            insertionOrder.append(postID)
            while insertionOrder.count > Self.capacity {
                let oldest = insertionOrder.removeFirst()
                storage[oldest] = nil
                embeddedChaptersStorage[oldest] = nil
            }
        }
    }

    func storeEmbeddedChapters(_ chapters: [ExternalAudioChapter], for postID: Int) {
        if embeddedChaptersStorage[postID] == nil, storage[postID] == nil {
            insertionOrder.append(postID)
            while insertionOrder.count > Self.capacity {
                let oldest = insertionOrder.removeFirst()
                storage[oldest] = nil
                embeddedChaptersStorage[oldest] = nil
            }
        }
        embeddedChaptersStorage[postID] = chapters
    }

    func invalidateAll() {
        storage.removeAll()
        embeddedChaptersStorage.removeAll()
        insertionOrder.removeAll()
    }
}
