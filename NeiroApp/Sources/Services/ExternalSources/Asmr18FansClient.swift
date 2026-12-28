import Foundation

/// 列表只请求精简帖子，再按本页去重术语 ID 批量补齐；沿用中性会话与 2 MiB 响应边界。
actor Asmr18FansClient {
    static let baseURL = URL(string: "https://asmr18.fans/")!
    private static let postFields = "id,slug,link,title.rendered,date_gmt,modified_gmt,categories,tags,cv,circle"
    private static let termFields = "id,name,slug,count,link"
    private static let termBatchSize = 100
    private static let termCacheCapacity = 2_048
    private static let detailCacheCapacity = 16

    private let session: URLSession
    private var categoryCache: [Asmr18FansTerm]?
    private var categoryTask: Pending<[Asmr18FansTerm]>?
    private var rankingCache: [ExternalSourceSortOrder: [URL]] = [:]
    private var termCache: [TermKey: Asmr18FansTerm] = [:]
    private var termOrder: [TermKey] = []
    private var details: [Int: Asmr18FansDetail] = [:]
    private var detailOrder: [Int] = []
    private var pendingDetails: [Int: Pending<Asmr18FansDetail>] = [:]
    private var generation: UInt64 = 0

    init(session: URLSession) { self.session = session }

    func list(keyword: String, categoryID: Int?, entity: (taxonomy: ExternalSourceTaxonomy, id: Int)?,
              sortOrder: ExternalSourceSortOrder = .latest,
              page: Int, pageSize: Int) async throws -> Asmr18FansPostPage {
        if sortOrder != .latest {
            return try await rankedList(keyword: keyword, entity: entity,
                                        sortOrder: sortOrder, page: page, pageSize: pageSize)
        }
        let response = try await requestPosts(keyword: keyword, categoryID: categoryID, entity: entity,
                                              page: page, pageSize: pageSize)
        return Asmr18FansPostPage(works: try await enrich(response.posts), totalCount: response.totalCount)
    }

    private func requestPosts(keyword: String, categoryID: Int?, entity: (taxonomy: ExternalSourceTaxonomy, id: Int)?,
                              page: Int, pageSize: Int, slugs: [String]? = nil) async throws
        -> (posts: [Asmr18FansPost], totalCount: Int) {
        var query = [URLQueryItem(name: "page", value: String(page)),
                     URLQueryItem(name: "per_page", value: String(pageSize)),
                     URLQueryItem(name: "_fields", value: Self.postFields)]
        if !keyword.isEmpty { query.append(URLQueryItem(name: "search", value: keyword)) }
        if let categoryID { query.append(URLQueryItem(name: "categories", value: String(categoryID))) }
        if let entity { query.append(URLQueryItem(name: entity.taxonomy.rawValue, value: String(entity.id))) }
        if let slugs { query.append(URLQueryItem(name: "slug", value: slugs.joined(separator: ","))) }
        let response = try await request(endpoint: "posts", query: query)
        let posts: [Asmr18FansPost] = try decode(response.data, endpoint: "posts")
        let total = try Self.totalCount(response.response, count: posts.count, page: page, pageSize: pageSize)
        var seen = Set<Int>()
        for post in posts {
            try validate(post)
            guard seen.insert(post.id).inserted,
                  categoryID.map({ post.categories.contains($0) }) ?? true else {
                throw malformed("posts", "duplicate ID or categories filter")
            }
            if let entity {
                let ids = entity.taxonomy == .cv ? post.cv : post.circle
                guard ids.contains(entity.id) else { throw malformed("posts", "entity filter") }
            }
        }
        return (posts, total)
    }

    /// 榜单是原站的完整有限列表。REST 仅取筛选交集，顺序始终以该榜单为准。
    private func rankedList(keyword: String, entity: (taxonomy: ExternalSourceTaxonomy, id: Int)?,
                            sortOrder: ExternalSourceSortOrder, page: Int, pageSize: Int) async throws -> Asmr18FansPostPage {
        let links = try await rankingLinks(for: sortOrder)
        let response = try await requestPosts(keyword: keyword, categoryID: nil, entity: entity,
                                              page: 1, pageSize: 100, slugs: links.map(\.lastPathComponent))
        let allowedLinks = Set(links)
        guard response.posts.allSatisfy({ allowedLinks.contains($0.link) }),
              Set(response.posts.map(\.link)).count == response.posts.count else {
            throw malformed("ranking", "posts outside ranking or duplicate permalink")
        }
        if keyword.isEmpty, entity == nil, response.posts.count != links.count {
            throw malformed("ranking", "missing ranked posts")
        }
        let postsByLink = Dictionary(uniqueKeysWithValues: response.posts.map { ($0.link, $0) })
        let orderedPosts = links.compactMap { postsByLink[$0] }
        let total = orderedPosts.count
        guard page > 0, (1...100).contains(pageSize),
              page <= max(1, total / pageSize + (total % pageSize == 0 ? 0 : 1)) else {
            throw malformed("ranking", "page out of range")
        }
        let start = (page - 1) * pageSize
        let posts = Array(orderedPosts[start..<min(start + pageSize, total)])
        return Asmr18FansPostPage(works: try await enrich(posts), totalCount: total)
    }

    private func rankingLinks(for sortOrder: ExternalSourceSortOrder) async throws -> [URL] {
        try Task.checkCancellation()
        if let cached = rankingCache[sortOrder] { return cached }
        let path: String
        switch sortOrder {
        case .trending: path = "trend"
        case .popular: path = "popularity"
        case .topRated: path = "rated"
        default: throw malformed("ranking", "sort order")
        }
        let revision = generation
        let url = Self.baseURL.appendingPathComponent(path, isDirectory: true)
        let html = try await requestHTML(url)
        let links = try Asmr18FansPageParser.parseRanking(html: html, pageURL: url)
        guard revision == generation else { throw CancellationError() }
        // 并发请求以先完成的榜单为准，翻页期间不让另一份响应改写排名。
        if let cached = rankingCache[sortOrder] { return cached }
        rankingCache[sortOrder] = links
        return links
    }

    func categories() async throws -> [Asmr18FansTerm] {
        try Task.checkCancellation()
        if let categoryCache { return categoryCache }
        let revision = generation
        let pending: Pending<[Asmr18FansTerm]>
        if let categoryTask { pending = categoryTask }
        else {
            pending = Pending(task: Task { try await self.requestCategories() })
            categoryTask = pending
        }
        do {
            let values = try await pending.task.value
            try Task.checkCancellation()
            guard revision == generation else { throw CancellationError() }
            if categoryTask?.token == pending.token {
                categoryTask = nil
                categoryCache = values
            }
            return values
        } catch {
            if revision == generation, categoryTask?.token == pending.token { categoryTask = nil }
            throw error
        }
    }

    /// 详情与文件树并行加载时共享解析结果；显式刷新后旧请求不能重新填充缓存。
    func detail(postID: Int) async throws -> Asmr18FansDetail {
        try Task.checkCancellation()
        if let cached = details[postID] { return cached }
        let revision = generation
        let pending: Pending<Asmr18FansDetail>
        if let existing = pendingDetails[postID] { pending = existing }
        else {
            pending = Pending(task: Task { try await self.requestDetail(postID: postID) })
            pendingDetails[postID] = pending
        }
        do {
            let detail = try await pending.task.value
            try Task.checkCancellation()
            guard revision == generation else { throw CancellationError() }
            if pendingDetails[postID]?.token == pending.token {
                pendingDetails[postID] = nil
                if details.updateValue(detail, forKey: postID) == nil {
                    detailOrder.append(postID)
                    if detailOrder.count > Self.detailCacheCapacity { details[detailOrder.removeFirst()] = nil }
                }
            }
            return detail
        } catch {
            if revision == generation, pendingDetails[postID]?.token == pending.token { pendingDetails[postID] = nil }
            throw error
        }
    }

    func invalidateCache() {
        generation &+= 1
        categoryTask?.task.cancel()
        categoryTask = nil
        categoryCache = nil
        rankingCache.removeAll()
        pendingDetails.values.forEach { $0.task.cancel() }
        pendingDetails.removeAll()
        details.removeAll()
        detailOrder.removeAll()
        termCache.removeAll()
        termOrder.removeAll()
    }

    private func requestCategories() async throws -> [Asmr18FansTerm] {
        let response = try await request(endpoint: TermKind.category.rawValue, query: [
            URLQueryItem(name: "per_page", value: "100"), URLQueryItem(name: "hide_empty", value: "false"),
            URLQueryItem(name: "_fields", value: Self.termFields)])
        let values: [Asmr18FansTerm] = try decode(response.data, endpoint: "categories")
        _ = try Self.totalCount(response.response, count: values.count, page: 1, pageSize: 100)
        for value in values { try validate(value, kind: .category) }
        let order = ["boys", "girls", "allages"]
        guard values.count == order.count, Set(values.map(\.slug)) == Set(order),
              Set(values.map(\.id)).count == values.count else { throw malformed("categories", "audience taxonomy") }
        return order.compactMap { slug in values.first { $0.slug == slug } }
    }

    private func requestDetail(postID: Int) async throws -> Asmr18FansDetail {
        let endpoint = "posts/\(postID)"
        let response = try await request(endpoint: endpoint, query: [URLQueryItem(name: "_fields", value: Self.postFields)])
        let post: Asmr18FansPost = try decode(response.data, endpoint: endpoint)
        try validate(post)
        guard post.id == postID else { throw malformed(endpoint, "post ID") }
        async let information = enrich([post])
        async let html = requestHTML(post.link)
        let (works, document) = try await (information, html)
        guard let work = works.first else { throw malformed(endpoint, "post metadata") }
        return Asmr18FansDetail(work: work, playback: try Asmr18FansPageParser.parseDetail(
            html: document, pageURL: post.link, postID: post.id))
    }

    /// 按新版播放器契约向同源签名接口请求限时分片前缀，并拼接校验 `.m3u8` 播放清单地址。
    func resolveSignedMediaURL(
        apiURL: URL,
        contentID: String,
        filePath: String,
        referer: URL
    ) async throws -> (url: URL, expiresAt: Date?) {
        guard var components = URLComponents(url: apiURL, resolvingAgainstBaseURL: false) else {
            throw malformed("play.php", "request URL")
        }
        components.queryItems = [URLQueryItem(name: "v", value: contentID)]
        guard let requestURL = components.url,
              Asmr18FansPageParser.isSiteURL(apiURL) else {
            throw malformed("play.php", "request URL")
        }
        let response = try await request(requestURL, contentType: "application/json", referer: referer)
        let payload: Asmr18FansPlayResponse = try decode(response.data, endpoint: "play.php")
        return try Asmr18FansPageParser.resolveSignedPlaylistURL(
            baseURLString: payload.u,
            filePath: filePath
        )
    }

    private func enrich(_ posts: [Asmr18FansPost]) async throws -> [Asmr18FansWorkInfo] {
        guard !posts.isEmpty else { return [] }
        async let audienceTerms = categories()
        async let voices = terms(.cv, ids: posts.flatMap(\.cv))
        async let circles = terms(.circle, ids: posts.flatMap(\.circle))
        async let tags = terms(.tag, ids: posts.flatMap(\.tags))
        let (audiences, cvTerms, circleTerms, tagTerms) = try await (audienceTerms, voices, circles, tags)
        let categoryTerms = Dictionary(uniqueKeysWithValues: audiences.map { ($0.id, $0) })
        return try posts.map { post in
            let selected = try ordered(post.categories, in: categoryTerms, endpoint: "categories")
            guard let audiencePath = post.link.path.split(separator: "/").first,
                  selected.contains(where: { $0.slug == audiencePath }) else { throw malformed("posts", "audience permalink") }
            return Asmr18FansWorkInfo(post: post, categories: selected,
                                     voices: try ordered(post.cv, in: cvTerms, endpoint: "cv"),
                                     circles: try ordered(post.circle, in: circleTerms, endpoint: "circle"),
                                     tags: try ordered(post.tags, in: tagTerms, endpoint: "tags"))
        }
    }

    private func terms(_ kind: TermKind, ids: [Int]) async throws -> [Int: Asmr18FansTerm] {
        let revision = generation
        var result: [Int: Asmr18FansTerm] = [:]
        let unique = Set(ids).sorted()
        for id in unique { result[id] = termCache[TermKey(kind: kind, id: id)] }
        let missing = unique.filter { result[$0] == nil }
        for offset in stride(from: 0, to: missing.count, by: Self.termBatchSize) {
            let batch = Array(missing[offset..<min(offset + Self.termBatchSize, missing.count)])
            let response = try await request(endpoint: kind.rawValue, query: [
                URLQueryItem(name: "include", value: batch.map(String.init).joined(separator: ",")),
                URLQueryItem(name: "per_page", value: String(Self.termBatchSize)),
                URLQueryItem(name: "_fields", value: Self.termFields)])
            let values: [Asmr18FansTerm] = try decode(response.data, endpoint: kind.rawValue)
            guard values.count == batch.count, Set(values.map(\.id)) == Set(batch) else {
                throw malformed(kind.rawValue, "include result IDs")
            }
            for value in values { try validate(value, kind: kind) }
            guard revision == generation else { throw CancellationError() }
            for value in values {
                result[value.id] = value
                let key = TermKey(kind: kind, id: value.id)
                if termCache.updateValue(value, forKey: key) == nil {
                    termOrder.append(key)
                    if termOrder.count > Self.termCacheCapacity { termCache[termOrder.removeFirst()] = nil }
                }
            }
        }
        return result
    }

    private func ordered(_ ids: [Int], in terms: [Int: Asmr18FansTerm], endpoint: String) throws -> [Asmr18FansTerm] {
        try ids.map { id in
            guard let term = terms[id] else { throw malformed(endpoint, "missing term \(id)") }
            return term
        }
    }

    private func validate(_ post: Asmr18FansPost) throws {
        guard post.id > 0, Asmr18FansPageParser.isSiteURL(post.link),
              let decodedSlug = post.slug.removingPercentEncoding, !decodedSlug.isEmpty,
              !decodedSlug.contains("/"), !decodedSlug.contains("\\"),
              post.link.path.split(separator: "/").count == 2,
              post.link.lastPathComponent == decodedSlug,
              !post.categories.isEmpty,
              !(try Asmr18FansPageParser.plainText(post.title.rendered)).isEmpty else {
            throw malformed("posts", "identity or title")
        }
        for ids in [post.categories, post.tags, post.cv, post.circle] {
            guard ids.count <= 2_048, ids.allSatisfy({ $0 > 0 }), Set(ids).count == ids.count else {
                throw malformed("posts", "taxonomy IDs")
            }
        }
        _ = try post.publishedDate()
        _ = try post.modifiedDate()
    }

    private func validate(_ term: Asmr18FansTerm, kind: TermKind) throws {
        guard term.id > 0, term.count >= 0, !term.name.isEmpty,
              !(try Asmr18FansPageParser.plainText(term.name)).isEmpty,
              let slug = term.slug.removingPercentEncoding, !slug.isEmpty,
              !slug.contains("/"), !slug.contains("\\"), slug != ".", slug != "..",
              Asmr18FansPageParser.isSiteURL(term.link), term.link.lastPathComponent == slug else {
            throw malformed(kind.rawValue, "term identity")
        }
        let path = term.link.path.split(separator: "/")
        let expectedPrefix = kind == .tag ? "genre" : kind.rawValue
        guard kind == .category ? path.count == 1 : (path.count == 2 && path.first == Substring(expectedPrefix)) else {
            throw malformed(kind.rawValue, "term permalink")
        }
    }

    private func request(endpoint: String, query: [URLQueryItem]) async throws -> (data: Data, response: URLResponse) {
        var components = URLComponents(url: Self.baseURL, resolvingAgainstBaseURL: false)!
        components.path = "/wp-json/wp/v2/" + endpoint
        components.queryItems = query
        guard let url = components.url else { throw malformed(endpoint, "request URL") }
        return try await request(url, contentType: "application/json")
    }

    private func requestHTML(_ url: URL) async throws -> String {
        let response = try await request(url, contentType: "text/html")
        return try ExternalHTTPValidator.decodeText(response.data)
    }

    private func request(_ url: URL, contentType: String, referer: URL? = nil) async throws -> (data: Data, response: URLResponse) {
        var request = try ExternalSourceRequestFactory.makeGET(url, accept: contentType)
        if let referer {
            request.setValue(referer.absoluteString, forHTTPHeaderField: "Referer")
        }
        let (bytes, response) = try await AppNetworkSessions.shared.current(session).bytes(for: request)
        try ExternalHTTPValidator.validate(response, expectedContentTypePrefix: contentType)
        guard ExternalHTTPValidator.statusCode(response) == 200, let finalURL = response.url,
              finalURL.scheme == url.scheme, finalURL.host == url.host, finalURL.port == url.port,
              finalURL.path == url.path, finalURL.user == nil, finalURL.password == nil, finalURL.fragment == nil,
              URLComponents(url: finalURL, resolvingAgainstBaseURL: false)?.queryItems
                == URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              response.expectedContentLength <= Int64(ExternalHTTPValidator.maximumBodyBytes) else {
            throw malformed(url.path, "response URL or size")
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < ExternalHTTPValidator.maximumBodyBytes else { throw malformed(url.path, "response size") }
            data.append(byte)
        }
        try Task.checkCancellation()
        return (data, response)
    }

    private func decode<Value: Decodable>(_ data: Data, endpoint: String) throws -> Value {
        do { return try JSONDecoder().decode(Value.self, from: data) }
        catch let error as DecodingError {
            let path: [CodingKey]
            switch error {
            case .keyNotFound(let key, let context): path = context.codingPath + [key]
            case .typeMismatch(_, let context), .valueNotFound(_, let context), .dataCorrupted(let context): path = context.codingPath
            @unknown default: path = []
            }
            throw malformed(endpoint, path.isEmpty ? "JSON" : path.map(\.stringValue).joined(separator: "."))
        }
    }

    private static func totalCount(_ response: URLResponse, count: Int, page: Int, pageSize: Int) throws -> Int {
        func integer(_ header: String) throws -> Int {
            guard let raw = ExternalHTTPValidator.header(response, name: header),
                  !raw.isEmpty, raw.utf8.allSatisfy({ (48...57).contains($0) }), let number = Int(raw) else {
                throw ExternalSourceError.malformedResponse(endpoint: "ASMR18Fans REST", field: header)
            }
            return number
        }
        let total = try integer("X-WP-Total")
        let pages = try integer("X-WP-TotalPages")
        guard page > 0, (1...100).contains(pageSize),
              pages == total / pageSize + (total % pageSize == 0 ? 0 : 1), page <= max(1, pages) else {
            throw ExternalSourceError.malformedResponse(endpoint: "ASMR18Fans REST", field: "pagination totals")
        }
        let expectedCount = min(pageSize, total - (page - 1) * pageSize)
        guard count == expectedCount else {
            throw ExternalSourceError.malformedResponse(endpoint: "ASMR18Fans REST", field: "page item count")
        }
        return total
    }

    private func malformed(_ endpoint: String, _ field: String) -> ExternalSourceError {
        .malformedResponse(endpoint: "ASMR18Fans " + endpoint, field: field)
    }

    private enum TermKind: String, Hashable { case category = "categories", cv, circle, tag = "tags" }
    private struct TermKey: Hashable { let kind: TermKind; let id: Int }
    private struct Pending<Value: Sendable> {
        let token = UUID()
        let task: Task<Value, Error>
    }
}

struct Asmr18FansTerm: Decodable, Sendable {
    let id: Int
    let name: String
    let slug: String
    let count: Int
    let link: URL
}

struct Asmr18FansPost: Decodable, Sendable {
    let id: Int
    let slug: String
    let link: URL
    let title: RenderedTitle
    let dateGMT: String?
    let modifiedGMT: String?
    let categories: [Int]
    let tags: [Int]
    let cv: [Int]
    let circle: [Int]
    struct RenderedTitle: Decodable, Sendable { let rendered: String }
    enum CodingKeys: String, CodingKey {
        case id, slug, link, title, categories, tags, cv, circle
        case dateGMT = "date_gmt", modifiedGMT = "modified_gmt"
    }

    func publishedDate() throws -> Date? { try Self.date(dateGMT, field: "date_gmt") }
    func modifiedDate() throws -> Date? { try Self.date(modifiedGMT, field: "modified_gmt") }

    private static func date(_ raw: String?, field: String) throws -> Date? {
        guard let raw else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        guard raw.count == 19, let date = formatter.date(from: raw + "Z"),
              formatter.string(from: date) == raw + "Z" else {
            throw ExternalSourceError.malformedResponse(endpoint: "ASMR18Fans posts", field: field)
        }
        return date
    }
}

struct Asmr18FansWorkInfo: Sendable {
    let post: Asmr18FansPost
    let categories: [Asmr18FansTerm]
    let voices: [Asmr18FansTerm]
    let circles: [Asmr18FansTerm]
    let tags: [Asmr18FansTerm]
}

struct Asmr18FansPostPage: Sendable {
    let works: [Asmr18FansWorkInfo]
    let totalCount: Int
}

struct Asmr18FansDetail: Sendable {
    let work: Asmr18FansWorkInfo
    let playback: Asmr18FansParsedDetail
}

private struct Asmr18FansPlayResponse: Decodable {
    let u: String
}
