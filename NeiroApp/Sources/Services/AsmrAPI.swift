import Foundation

/// 以请求页码判断首页空结果，避免错误的响应页码掩盖业务异常。
/// 末页后的空结果和 totalCount 为零的空库均合法。
private func worksListValidator(requestedPage: Int) -> (WorksResponse) -> BusinessValidation {
    { resp in
        if resp.works.isEmpty && resp.pagination.totalCount > 0 && requestedPage == 1 {
            return .anomaly("首页空但 totalCount>0")
        }
        return .ok
    }
}

/// 榜单沿用作品列表的首页空结果判定。
private func popularRankingValidator(requestedPage: Int) -> (PopularRankingResponse) -> BusinessValidation {
    { resp in
        if resp.works.isEmpty && resp.pagination.totalCount > 0 && requestedPage == 1 {
            return .anomaly("首页空但 totalCount>0")
        }
        return .ok
    }
}

/// 提供 asmr.one 浏览、搜索、播放和账户操作的类型化接口。
/// 请求与认证统一委托 APIClient；账户令牌由 AuthSession 管理。
@MainActor
final class AsmrAPI: ObservableObject {
    let client: APIClient

    init(client: APIClient = APIClient()) {
        self.client = client
    }

    // MARK: - 作品列表

    private struct SelfHostedWorksSortAttempt {
        let orderValue: String
        let extraQuery: [URLQueryItem]
    }

    /// 针对自建 Kikoeru 多分支后端统一适配排序与年龄过滤参数，命中 400/500 时顺延回退。
    private static func selfHostedSortAttempts(order: WorkOrder, sort: WorkSort) -> [SelfHostedWorksSortAttempt] {
        let candidates: [SelfHostedWorksSortAttempt]
        switch order {
        case .createdAt:
            candidates = [
                SelfHostedWorksSortAttempt(orderValue: "created_at", extraQuery: []),
                SelfHostedWorksSortAttempt(orderValue: "create_date", extraQuery: []),
                SelfHostedWorksSortAttempt(orderValue: "release", extraQuery: [])
            ]
        case .nsfw:
            let nsfwFlag = sort == .asc ? "1" : "2"
            candidates = [
                SelfHostedWorksSortAttempt(orderValue: "release", extraQuery: [URLQueryItem(name: "nsfw", value: nsfwFlag)]),
                SelfHostedWorksSortAttempt(orderValue: "nsfw", extraQuery: []),
                SelfHostedWorksSortAttempt(orderValue: "release", extraQuery: [])
            ]
        case .userRating:
            candidates = [
                SelfHostedWorksSortAttempt(orderValue: "rating", extraQuery: []),
                SelfHostedWorksSortAttempt(orderValue: "release", extraQuery: [])
            ]
        default:
            candidates = [
                SelfHostedWorksSortAttempt(orderValue: order.apiValue, extraQuery: []),
                SelfHostedWorksSortAttempt(orderValue: "release", extraQuery: [])
            ]
        }
        var seen = Set<String>()
        return candidates.filter { attempt in
            let suffix = attempt.extraQuery.map { "\($0.name)=\($0.value ?? "")" }.joined(separator: "&")
            return seen.insert("\(attempt.orderValue)|\(suffix)").inserted
        }
    }

    private func fetchWorksResilient(
        order: WorkOrder,
        sort: WorkSort,
        operation: (String, [URLQueryItem]) async throws -> WorksResponse
    ) async throws -> WorksResponse {
        guard client.isSelfHostedActive else {
            return try await operation(order.apiValue, [])
        }
        let attempts = Self.selfHostedSortAttempts(order: order, sort: sort)
        var lastError: Error?
        for (index, attempt) in attempts.enumerated() {
            do {
                return try await operation(attempt.orderValue, attempt.extraQuery)
            } catch AsmrAPIError.httpStatus(let code, let body)
                        where (code == 400 || code == 500) && index + 1 < attempts.count {
                lastError = AsmrAPIError.httpStatus(code, body)
                continue
            } catch {
                throw error
            }
        }
        if let lastError { throw lastError }
        return try await operation(order.apiValue, [])
    }

    /// 获取作品列表；subtitle 为 1 时仅包含带字幕作品。
    func getWorks(page: Int = 1,
                  pageSize: Int = 40,
                  order: WorkOrder = .release,
                  sort: WorkSort = .desc,
                  subtitle: Int = 0,
                  includeTranslation: Bool = true,
                  seed: Int = 21,
                  nsfw: Int? = nil) async throws -> WorksResponse {
        try await fetchWorksResilient(order: order, sort: sort) { orderValue, extraQuery in
            var query = [
                URLQueryItem(name: "page", value: "\(page)"),
                URLQueryItem(name: "pageSize", value: "\(pageSize)"),
                URLQueryItem(name: "order", value: orderValue),
                URLQueryItem(name: "sort", value: order.normalizedSort(sort).rawValue),
                URLQueryItem(name: "subtitle", value: "\(subtitle)"),
                URLQueryItem(name: "includeTranslationWorks", value: "\(includeTranslation)"),
                URLQueryItem(name: "seed", value: "\(seed)")
            ]
            if let nsfw {
                query.append(URLQueryItem(name: "nsfw", value: "\(nsfw)"))
                query.append(contentsOf: extraQuery.filter { $0.name != "nsfw" })
            } else {
                query.append(contentsOf: extraQuery)
            }
            return try await client.get("/api/works", query: query,
                                        as: WorksResponse.self,
                                        capability: order.requiresAccount ? .accountRead : .publicMetadataRead,
                                        validator: worksListValidator(requestedPage: page))
        }
    }

    /// 获取无需登录的分页随机推荐。
    /// 使用 `order=random`；`betterRandom` 仅返回单条精选结果，不适合作为分页源。
    /// 调用方在翻页时复用 seed，避免排序漂移。
    func getPublicRecommendation(page: Int = 1,
                                  pageSize: Int = 20,
                                  subtitle: Int = 0,
                                  seed: Int) async throws -> WorksResponse {
        try await client.get("/api/works", query: [
            URLQueryItem(name: "page", value: "\(page)"),
            URLQueryItem(name: "pageSize", value: "\(pageSize)"),
            URLQueryItem(name: "order", value: "random"),
            URLQueryItem(name: "sort", value: "desc"),
            URLQueryItem(name: "subtitle", value: "\(subtitle)"),
            URLQueryItem(name: "includeTranslationWorks", value: "true"),
            URLQueryItem(name: "seed", value: "\(seed)")
        ], as: WorksResponse.self,
           capability: .publicMetadataRead,
           validator: worksListValidator(requestedPage: page))
    }

    /// 作品详情。
    /// `endpoint` 非空时固定请求该端点（字幕匹配 lane 隔离），错误不做镜像回退。
    func getWork(id: Int, endpoint: APIEndpoint? = nil) async throws -> Work {
        try await client.get("/api/work/\(id)", query: [
            URLQueryItem(name: "v", value: "2")
        ], as: Work.self,
           capability: .publicMetadataRead,
           pinnedEndpoint: endpoint)
    }

    /// 文件树。
    func getTracks(id: Int) async throws -> [TrackNode] {
        try await client.get("/api/tracks/\(id)", as: [TrackNode].self,
           capability: .publicMetadataRead)
    }

    /// 自建服务器的扁平目录浏览接口（仅当服务器主动声明支持目录模式时调用）。
    func getSelfHostedDirectories(path: String = "", page: Int = 1, pageSize: Int = 60) async throws -> SelfHostedDirectoryResponse {
        try await client.get("/api/directories", query: [
            URLQueryItem(name: "path", value: path),
            URLQueryItem(name: "page", value: "\(page)"),
            URLQueryItem(name: "pageSize", value: "\(pageSize)")
        ], as: SelfHostedDirectoryResponse.self, capability: .publicMetadataRead)
    }

    /// 自建服务器的目录关键词检索。
    func searchSelfHostedDirectories(keyword: String, page: Int = 1, pageSize: Int = 60) async throws -> SelfHostedDirectoryResponse {
        try await client.get("/api/directories/search", query: [
            URLQueryItem(name: "keyword", value: keyword),
            URLQueryItem(name: "page", value: "\(page)"),
            URLQueryItem(name: "pageSize", value: "\(pageSize)")
        ], as: SelfHostedDirectoryResponse.self, capability: .publicMetadataRead)
    }

    /// 搜索表达式须保持未编码，由 APIClient 统一编码，避免百分号被二次编码。
    /// withPlaylistStatus 使用动态发现的列表 UUID，未发现时可留空。
    /// `endpoint` 非空时固定请求该端点，供字幕匹配 lane 使用。
    func search(expression: String,
                page: Int = 1,
                pageSize: Int = 20,
                order: WorkOrder = .createdAt,
                sort: WorkSort = .desc,
                subtitle: Int = 0,
                includeTranslation: Bool = true,
                withPlaylistStatus: [String] = [],
                seed: Int? = nil,
                endpoint: APIEndpoint? = nil,
                isAdvance: Bool = false) async throws -> WorksResponse {
        try await fetchWorksResilient(order: order, sort: sort) { orderValue, extraQuery in
            var query = [
                URLQueryItem(name: "order", value: orderValue),
                URLQueryItem(name: "sort", value: sort.rawValue),
                URLQueryItem(name: "page", value: "\(page)"),
                URLQueryItem(name: "pageSize", value: "\(pageSize)"),
                URLQueryItem(name: "subtitle", value: "\(subtitle)"),
                URLQueryItem(name: "includeTranslationWorks", value: "\(includeTranslation)")
            ]
            query.append(contentsOf: extraQuery)
            if let seed, order == .random {
                query.append(URLQueryItem(name: "seed", value: "\(seed)"))
            }
            if !withPlaylistStatus.isEmpty {
                for uuid in withPlaylistStatus {
                    query.append(URLQueryItem(name: "withPlaylistStatus[]", value: uuid))
                }
            }
            let capability: RequestCapability = order.requiresAccount ? .accountRead : .publicMetadataRead
            let validator = worksListValidator(requestedPage: page)
            if isAdvance && client.isSelfHostedActive {
                var queryAdvance = [
                    URLQueryItem(name: "keyword", value: expression),
                    URLQueryItem(name: "isAdvance", value: "1")
                ]
                queryAdvance.append(contentsOf: query)
                return try await client.get("/api/search", query: queryAdvance,
                                            as: WorksResponse.self,
                                            capability: capability,
                                            validator: validator,
                                            pinnedEndpoint: endpoint)
            }
            do {
                return try await client.search(expression: expression, query: query,
                                               as: WorksResponse.self,
                                               capability: capability,
                                               validator: validator,
                                               pinnedEndpoint: endpoint)
            } catch AsmrAPIError.httpStatus(let code, _) where client.isSelfHostedActive && (code == 404 || code == 405) {
                // Number178 等新版 Kikoeru 后端使用 GET /api/search?keyword=...&isAdvance=0。
                var queryFallback = [
                    URLQueryItem(name: "keyword", value: expression),
                    URLQueryItem(name: "isAdvance", value: "0")
                ]
                queryFallback.append(contentsOf: query)
                return try await client.get("/api/search", query: queryFallback,
                                            as: WorksResponse.self,
                                            capability: capability,
                                            validator: validator,
                                            pinnedEndpoint: endpoint)
            }
        }
    }

    /// 当前路由策略下可用的公开读取端点；字幕匹配以它建立并发 lane。
    var lookupEndpoints: [APIEndpoint] { client.lookupEndpoints }

    /// 表达式超过 500 字符或含本地字幕条件时使用 POST 搜索；表达式保持未编码。
    func searchPost(expression: String,
                    page: Int = 1,
                    pageSize: Int = 20,
                    order: WorkOrder = .createdAt,
                    sort: WorkSort = .desc,
                    subtitle: Int = 0,
                    localSubtitledWorks: [String] = [],
                    includeTranslation: Bool = true,
                    withPlaylistStatus: [String] = [],
                    seed: Int? = nil) async throws -> WorksResponse {
        struct Body: Encodable {
            let keyword: String
            let order: String
            let sort: String
            let page: Int
            let pageSize: Int
            let subtitle: Int
            let localSubtitledWorks: [String]
            let includeTranslationWorks: Bool
            let withPlaylistStatus: [String]
            let seed: Int?
        }
        return try await client.post("/api/search/",
            body: Body(keyword: expression,
                       order: order.apiValue,
                       sort: sort.rawValue,
                       page: page,
                       pageSize: pageSize,
                       subtitle: subtitle,
                       localSubtitledWorks: localSubtitledWorks,
                       includeTranslationWorks: includeTranslation,
                       withPlaylistStatus: withPlaylistStatus,
                       seed: (order == .random ? seed : nil)),
            as: WorksResponse.self,
            capability: order.requiresAccount ? .accountRead : .publicReadOnlyPost,
            validator: worksListValidator(requestedPage: page))
    }

    func getTags() async throws -> [Tag] {
        try await client.get("/api/tags/", as: [Tag].self,
           capability: .publicMetadataRead)
    }

    func getVas() async throws -> [Va] {
        try await client.get("/api/vas/", as: [Va].self,
           capability: .publicMetadataRead)
    }

    func getCircles() async throws -> [Work.Circle] {
        try await client.get("/api/circles/", as: [Work.Circle].self,
           capability: .publicMetadataRead)
    }

    // MARK: - 搜索实体索引

    /// 返回包含 count/i18n 的标签索引，供搜索候选过滤与排序。
    func getTagEntities() async throws -> [SearchEntity] {
        try await client.get("/api/tags/", as: [SearchEntity].self,
           capability: .publicMetadataRead)
    }

    func getVaEntities() async throws -> [SearchEntity] {
        try await client.get("/api/vas/", as: [SearchEntity].self,
           capability: .publicMetadataRead)
    }

    func getCircleEntities() async throws -> [SearchEntity] {
        try await client.get("/api/circles/", as: [SearchEntity].self,
           capability: .publicMetadataRead)
    }

    func getWorksByTag(tagId: Int, page: Int = 1, pageSize: Int = 40,
                       order: WorkOrder = .release, sort: WorkSort = .desc,
                       subtitle: Int = 0) async throws -> WorksResponse {
        try await fetchWorksResilient(order: order, sort: sort) { orderValue, extraQuery in
            var query = [
                URLQueryItem(name: "page", value: "\(page)"),
                URLQueryItem(name: "pageSize", value: "\(pageSize)"),
                URLQueryItem(name: "order", value: orderValue),
                URLQueryItem(name: "sort", value: sort.rawValue),
                URLQueryItem(name: "subtitle", value: "\(subtitle)"),
                URLQueryItem(name: "seed", value: "21")
            ]
            query.append(contentsOf: extraQuery)
            return try await client.get("/api/tags/\(tagId)/works", query: query,
                                        as: WorksResponse.self,
                                        capability: .publicMetadataRead,
                                        validator: worksListValidator(requestedPage: page))
        }
    }

    // MARK: - 标签投票

    /// 向作品附加已有标签；需登录，服务端可能要求绑定邮箱。
    func attachTagsToWork(workID: Int, tagIDs: [Int]) async throws {
        struct AttachBody: Encodable {
            let workID: Int
            let tagIDs: [Int]
            enum CodingKeys: String, CodingKey {
                case workID = "workID"
                case tagIDs = "tagIDs"
            }
        }
        _ = try await client.post(
            "/api/vote/attach-tags-to-work",
            body: AttachBody(workID: workID, tagIDs: tagIDs),
            as: EmptyResponse.self,
            capability: .accountMutation)
    }

    /// 对作品标签投票；status 为 0 撤销、1 赞成、2 反对。
    func voteWorkTag(workID: Int, tagID: Int, status: Int) async throws {
        struct VoteBody: Encodable {
            let workID: Int
            let tagID: Int
            let status: Int
            enum CodingKeys: String, CodingKey {
                case workID = "workID"
                case tagID = "tagID"
                case status
            }
        }
        _ = try await client.post(
            "/api/vote/vote-work-tag",
            body: VoteBody(workID: workID, tagID: tagID, status: status),
            as: EmptyResponse.self,
            capability: .accountMutation)
    }

    func getWorksByVa(vaId: String, page: Int = 1, pageSize: Int = 40,
                      order: WorkOrder = .release, sort: WorkSort = .desc,
                      subtitle: Int = 0) async throws -> WorksResponse {
        try await fetchWorksResilient(order: order, sort: sort) { orderValue, extraQuery in
            var query = [
                URLQueryItem(name: "page", value: "\(page)"),
                URLQueryItem(name: "pageSize", value: "\(pageSize)"),
                URLQueryItem(name: "order", value: orderValue),
                URLQueryItem(name: "sort", value: sort.rawValue),
                URLQueryItem(name: "subtitle", value: "\(subtitle)"),
                URLQueryItem(name: "seed", value: "21")
            ]
            query.append(contentsOf: extraQuery)
            return try await client.get("/api/vas/\(vaId)/works", query: query,
                                        as: WorksResponse.self,
                                        capability: .publicMetadataRead,
                                        validator: worksListValidator(requestedPage: page))
        }
    }

    func getWorksByCircle(circleId: Int, page: Int = 1, pageSize: Int = 40,
                          order: WorkOrder = .release, sort: WorkSort = .desc,
                          subtitle: Int = 0) async throws -> WorksResponse {
        try await fetchWorksResilient(order: order, sort: sort) { orderValue, extraQuery in
            var query = [
                URLQueryItem(name: "page", value: "\(page)"),
                URLQueryItem(name: "pageSize", value: "\(pageSize)"),
                URLQueryItem(name: "order", value: orderValue),
                URLQueryItem(name: "sort", value: sort.rawValue),
                URLQueryItem(name: "subtitle", value: "\(subtitle)"),
                URLQueryItem(name: "seed", value: "21")
            ]
            query.append(contentsOf: extraQuery)
            return try await client.get("/api/circles/\(circleId)/works", query: query,
                                        as: WorksResponse.self,
                                        capability: .publicMetadataRead,
                                        validator: worksListValidator(requestedPage: page))
        }
    }

    /// 热门推荐。
    func getPopularWorks(page: Int = 1, pageSize: Int = 20,
                         subtitle: Int = 0) async throws -> WorksResponse {
        struct PopularBody: Encodable {
            let keyword: String
            let page: Int
            let pageSize: Int
            let subtitle: Int
            let localSubtitledWorks: [String]
            let withPlaylistStatus: [String]
        }
        return try await client.post("/api/recommender/popular",
                                     body: PopularBody(keyword: " ",
                                                       page: page,
                                                       pageSize: pageSize,
                                                       subtitle: subtitle,
                                                       localSubtitledWorks: [],
                                                       withPlaylistStatus: []),
                                     as: WorksResponse.self,
                                     capability: .publicReadOnlyPost,
                                     validator: worksListValidator(requestedPage: page))
    }

    /// 获取保留排名历史的官方榜单；周期与分类由客户端筛选，默认拉取 100 项覆盖榜单池。
    func getPopularRanking(page: Int = 1,
                           pageSize: Int = 100,
                           subtitle: Int = 0) async throws -> PopularRankingResponse {
        try await client.post("/api/recommender/popular",
                              body: PopularRankingRequest(keyword: " ",
                                                          page: page,
                                                          pageSize: pageSize,
                                                          subtitle: subtitle),
                              as: PopularRankingResponse.self,
                              capability: .publicReadOnlyPost,
                              validator: popularRankingValidator(requestedPage: page))
    }

    /// 获取账户的个性化推荐；recommenderUuid 来自当前用户，withPlaylistStatus 使用动态发现的收藏列表 UUID。
    func recommendForUser(recommenderUuid: String,
                          page: Int = 1,
                          pageSize: Int = 20,
                          subtitle: Int = 0,
                          withPlaylistStatus: [String] = []) async throws -> WorksResponse {
        struct Body: Encodable {
            let keyword: String
            let recommenderUuid: String
            let page: Int
            let pageSize: Int
            let subtitle: Int
            let localSubtitledWorks: [String]
            let withPlaylistStatus: [String]
        }
        return try await client.post("/api/recommender/recommend-for-user",
                                     body: Body(keyword: " ",
                                                recommenderUuid: recommenderUuid,
                                                page: page,
                                                pageSize: pageSize,
                                                subtitle: subtitle,
                                                localSubtitledWorks: [],
                                                withPlaylistStatus: withPlaylistStatus),
                                     as: WorksResponse.self,
                                     capability: .accountRead,
                                     validator: worksListValidator(requestedPage: page))
    }

    /// 获取相似作品；itemID 使用数值作品 ID，服务端排除当前作品。
    /// 无需登录，withPlaylistStatus 可留空。
    func getSimilarWorks(itemID: Int,
                         page: Int = 1,
                         pageSize: Int = 20,
                         keyword: String = "",
                         withPlaylistStatus: [String] = []) async throws -> WorksResponse {
        struct Body: Encodable {
            let keyword: String
            let itemId: Int
            let page: Int
            let pageSize: Int
            let localSubtitledWorks: [String]
            let withPlaylistStatus: [String]
        }
        return try await client.post("/api/recommender/item-neighbors",
                                     body: Body(keyword: keyword,
                                                itemId: itemID,
                                                page: page,
                                                pageSize: pageSize,
                                                localSubtitledWorks: [],
                                                withPlaylistStatus: withPlaylistStatus),
                                     as: WorksResponse.self,
                                     capability: .publicReadOnlyPost,
                                     validator: worksListValidator(requestedPage: page))
    }

    /// 获取当前用户的作品状态；filter 使用 ReviewProgress.filterValue，nil 返回所有有评论记录的作品。
    func getUserReviews(filter: String? = nil,
                       page: Int = 1,
                       pageSize: Int = 20,
                       order: ReviewOrder = .markedAt,
                       sort: WorkSort = .desc) async throws -> WorksResponse {
        if client.isSelfHostedActive {
            let candidates: [String]
            switch order {
            case .markedAt:
                candidates = ["updated_at", "release"]
            case .r18, .allAges:
                candidates = ["release", "nsfw"]
            case .userRating:
                candidates = ["rating", "release"]
            default:
                candidates = [order.apiValue, "release"]
            }
            var seen = Set<String>()
            let uniqueOrders = candidates.filter { seen.insert($0).inserted }
            var lastError: Error?
            for (index, orderValue) in uniqueOrders.enumerated() {
                var query = [
                    URLQueryItem(name: "order", value: orderValue),
                    URLQueryItem(name: "sort", value: order.sortOnSelection(from: sort).rawValue),
                    URLQueryItem(name: "page", value: "\(page)"),
                    URLQueryItem(name: "pageSize", value: "\(pageSize)")
                ]
                if let filter {
                    query.append(URLQueryItem(name: "filter", value: filter))
                }
                do {
                    return try await client.get("/api/review", query: query, as: WorksResponse.self,
                                                capability: .accountRead,
                                                validator: worksListValidator(requestedPage: page))
                } catch AsmrAPIError.httpStatus(let code, let body)
                            where (code == 400 || code == 500) && index + 1 < uniqueOrders.count {
                    lastError = AsmrAPIError.httpStatus(code, body)
                    continue
                }
            }
            if let lastError { throw lastError }
        }
        var query = [
            URLQueryItem(name: "order", value: order.apiValue),
            URLQueryItem(name: "sort", value: sort.rawValue),
            URLQueryItem(name: "page", value: "\(page)"),
            URLQueryItem(name: "pageSize", value: "\(pageSize)")
        ]
        if let filter {
            query.append(URLQueryItem(name: "filter", value: filter))
        }
        return try await client.get("/api/review", query: query, as: WorksResponse.self,
                                    capability: .accountRead,
                                    validator: worksListValidator(requestedPage: page))
    }

    // MARK: - 媒体 URL

    func coverURL(workId: Int, type: String = "main") -> URL {
        client.coverURL(workId: workId, type: type)
    }

    /// 解析播放列表封面；相对路径按当前端点解析为绝对 URL，避免图片加载器收到相对地址。
    func playlistCoverURL(from urlString: String?) -> URL? {
        let raw = urlString?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !raw.isEmpty else { return nil }
        if let url = URL(string: raw), url.scheme != nil {
            return url
        }
        return URL(string: raw, relativeTo: client.effectiveBaseURL)?.absoluteURL
    }

    func playlistCustomCoverURL(id: String, version: String? = nil) -> URL {
        client.playlistCustomCoverURL(id: id, version: version)
    }

    func streamURL(workId: Int, fileId: String) -> URL {
        client.streamURL(workId: workId, fileId: fileId)
    }

    func downloadURL(workId: Int, fileId: String) -> URL {
        client.downloadURL(workId: workId, fileId: fileId)
    }

    // MARK: - 认证

    /// 登录并返回响应模型；令牌持久化由 AuthSession 管理，密码不落盘、不记录日志。
    /// 需要绑定账户端点时使用 loginWithEndpoint。
    func login(name: String, password: String) async throws -> LoginResponse {
        try await loginWithEndpoint(name: name, password: password).value
    }

    /// 返回登录响应与实际成功端点；AuthSession 须校验任务代次、响应并成功保存 Keychain 后才提交绑定。
    func loginWithEndpoint(name: String, password: String) async throws -> EndpointBoundResponse<LoginResponse> {
        struct LoginBody: Encodable {
            let name: String
            let password: String
        }
        // 官方主站登录固定绕过自建源路由覆盖，避免浏览自建服时添加/登录主站账号误发往自建服。
        return try await client.postWithEndpoint("/api/auth/me",
                                     body: LoginBody(name: name, password: password),
                                     as: LoginResponse.self,
                                     capability: .authentication,
                                     ignoresSelfHostedOverride: true)
    }

    /// 读取携带 Bearer 的当前用户信息；需要绑定账户端点时使用 getCurrentUserWithEndpoint。
    func getCurrentUser() async throws -> AuthMeResponse {
        try await getCurrentUserWithEndpoint().value
    }

    /// 当前用户回执（模型 + 实际成功端点）。供 AuthSession 恢复校验通过后提交 authority。
    func getCurrentUserWithEndpoint() async throws -> EndpointBoundResponse<AuthMeResponse> {
        // 官方会话恢复固定绕过自建源路由覆盖，防止冷启动或切回主站时把自建服用户写入主站账号表。
        try await client.getWithEndpoint("/api/auth/me", as: AuthMeResponse.self,
                            capability: .accountRead,
                            ignoresSelfHostedOverride: true)
    }

    // MARK: - 系统收藏与播放列表

    private func selfHostedPlaylistCall<T>(_ operation: () async throws -> T) async throws -> T {
        do {
            return try await operation()
        } catch AsmrAPIError.httpStatus(404, _) {
            throw AsmrAPIError.custom(NeiroLocalization.string("当前自建服务器暂不支持播放列表"))
        }
    }

    /// 获取当前用户的播放列表；官方主站走 `/api/playlist/get-playlists`，自建服走 RESTful `/api/playlists`。
    func getUserPlaylists(page: Int = 1, pageSize: Int = 20,
                          filterBy: String = "all") async throws -> PlaylistsResponse {
        if client.isSelfHostedActive {
            let owner = client.selfHostedOwnerName
            let resp = try await selfHostedPlaylistCall {
                try await client.get("/api/playlists", as: SelfHostedPlaylistsResponse.self, capability: .accountRead)
            }
            let mapped = resp.playlists.map { $0.summary.withOwnerIfMissing(owner) }
            return PlaylistsResponse(
                playlists: mapped,
                pagination: PlaylistPagination(currentPage: 1, pageSize: max(20, mapped.count), totalCount: mapped.count)
            )
        }
        return try await client.get("/api/playlist/get-playlists", query: [
            URLQueryItem(name: "page", value: "\(page)"),
            URLQueryItem(name: "pageSize", value: "\(pageSize)"),
            URLQueryItem(name: "filterBy", value: filterBy)
        ], as: PlaylistsResponse.self,
           capability: .accountRead)
    }

    /// 获取指定播放列表的分页作品。
    func getPlaylistWorks(id: String, page: Int = 1,
                          pageSize: Int = 20) async throws -> PlaylistWorksResponse {
        if client.isSelfHostedActive {
            let detail = try await selfHostedPlaylistCall {
                try await client.get("/api/playlists/\(id)", as: SelfHostedPlaylistDetailResponse.self, capability: .accountRead)
            }
            let allWorks = detail.works
            let safeSize = max(1, pageSize)
            let startIndex = max(0, (page - 1) * safeSize)
            let endIndex = min(allWorks.count, startIndex + safeSize)
            let slice = startIndex < endIndex ? Array(allWorks[startIndex..<endIndex]) : []
            return PlaylistWorksResponse(
                works: slice,
                pagination: PlaylistPagination(currentPage: page, pageSize: safeSize, totalCount: allWorks.count)
            )
        }
        return try await client.get("/api/playlist/get-playlist-works", query: [
            URLQueryItem(name: "id", value: id),
            URLQueryItem(name: "page", value: "\(page)"),
            URLQueryItem(name: "pageSize", value: "\(pageSize)")
        ], as: PlaylistWorksResponse.self,
           capability: .accountRead)
    }

    func getPlaylistMetadata(id: String) async throws -> PlaylistMetadata {
        if client.isSelfHostedActive {
            let owner = client.selfHostedOwnerName
            let detail = try await selfHostedPlaylistCall {
                try await client.get("/api/playlists/\(id)", as: SelfHostedPlaylistDetailResponse.self, capability: .accountRead)
            }
            return detail.playlist.withOwnerIfMissing(owner)
        }
        return try await client.get("/api/playlist/get-playlist-metadata", query: [
            URLQueryItem(name: "id", value: id)
        ], as: PlaylistMetadata.self,
           capability: .accountRead)
    }

    /// 创建播放列表；privacy 为 0 私享、1 不公开、2 公开，空白 description 省略。
    func createPlaylist(name: String,
                        privacy: Int = 0,
                        locale: String = "zh-CN",
                        description: String? = nil,
                        works: [Int] = []) async throws -> CreatePlaylistResponse {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedLocale = locale.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedDesc = description?.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalDesc = (trimmedDesc?.isEmpty ?? true) ? nil : trimmedDesc

        if client.isSelfHostedActive {
            struct SelfHostedBody: Encodable {
                let name: String
                let description: String?
            }
            let created = try await selfHostedPlaylistCall {
                try await client.post("/api/playlists",
                                      body: SelfHostedBody(name: trimmedName, description: finalDesc),
                                      as: CreatePlaylistResponse.self,
                                      capability: .accountMutation)
            }
            if !works.isEmpty {
                try await addWorksToPlaylist(playlistID: created.id, works: works)
            }
            return created
        }

        struct Body: Encodable {
            let name: String
            let privacy: Int
            let locale: String
            let description: String?
            let works: [Int]
        }
        return try await client.post("/api/playlist/create-playlist",
                                     body: Body(name: trimmedName,
                                                privacy: privacy,
                                                locale: trimmedLocale,
                                                description: finalDesc,
                                                works: works),
                                     as: CreatePlaylistResponse.self,
                                     capability: .accountMutation)
    }

    /// 分页查询作品在当前账户播放列表中的归属状态。
    func getWorkPlaylistMembership(workID: Int, page: Int = 1,
                                   pageSize: Int = 100,
                                   version: Int = 2) async throws -> WorkPlaylistMembershipResponse {
        if client.isSelfHostedActive {
            let resp = try await selfHostedPlaylistCall {
                try await client.get("/api/playlists",
                                     query: [URLQueryItem(name: "workId", value: "\(workID)")],
                                     as: SelfHostedPlaylistsResponse.self,
                                     capability: .accountRead)
            }
            let entries = resp.playlists.map {
                PlaylistMembershipEntry(id: $0.summary.id, name: $0.summary.name, exist: $0.containsWork ?? false)
            }
            return WorkPlaylistMembershipResponse(
                playlists: entries,
                pagination: PlaylistPagination(currentPage: 1, pageSize: max(1, entries.count), totalCount: entries.count)
            )
        }
        return try await client.get("/api/playlist/get-work-exist-status-in-my-playlists", query: [
            URLQueryItem(name: "workID", value: "\(workID)"),
            URLQueryItem(name: "page", value: "\(page)"),
            URLQueryItem(name: "pageSize", value: "\(pageSize)"),
            URLQueryItem(name: "version", value: "\(version)")
        ], as: WorkPlaylistMembershipResponse.self,
           capability: .accountRead)
    }

    func addWorksToPlaylist(playlistID: String, works: [Int]) async throws {
        if client.isSelfHostedActive {
            struct SelfHostedBody: Encodable {
                let workIds: [Int]
            }
            _ = try await selfHostedPlaylistCall {
                try await client.post("/api/playlists/\(playlistID)/works",
                                      body: SelfHostedBody(workIds: works),
                                      as: EmptyResponse.self,
                                      capability: .accountMutation)
            }
            return
        }
        struct Body: Encodable {
            let id: String
            let works: [Int]
        }
        _ = try await client.post("/api/playlist/add-works-to-playlist",
                                  body: Body(id: playlistID, works: works),
                                  as: EmptyResponse.self,
                                  capability: .accountMutation)
    }

    func removeWorksFromPlaylist(playlistID: String, works: [Int]) async throws {
        if client.isSelfHostedActive {
            for workID in works {
                _ = try await selfHostedPlaylistCall {
                    try await client.delete("/api/playlists/\(playlistID)/works/\(workID)",
                                            as: EmptyResponse.self,
                                            capability: .accountMutation)
                }
            }
            return
        }
        struct Body: Encodable {
            let id: String
            let works: [Int]
        }
        _ = try await client.post("/api/playlist/remove-works-from-playlist",
                                  body: Body(id: playlistID, works: works),
                                  as: EmptyResponse.self,
                                  capability: .accountMutation)
    }

    // MARK: - 播放列表管理

    /// 编辑播放列表；privacy 为 0 私享、1 不公开、2 公开。
    /// description 为 nil 或空白时发送空字符串，以清除已有描述。
    func editPlaylistMetadata(id: String, name: String,
                              privacy: Int,
                              description: String?) async throws -> PlaylistMetadata {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalDesc = description?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if client.isSelfHostedActive {
            let owner = client.selfHostedOwnerName
            struct SelfHostedBody: Encodable {
                let name: String
                let description: String
            }
            let updated = try await selfHostedPlaylistCall {
                try await client.put("/api/playlists/\(id)",
                                     body: SelfHostedBody(name: trimmedName, description: finalDesc),
                                     as: SelfHostedPlaylistEnvelope.self,
                                     capability: .accountMutation)
            }
            return updated.playlist.withOwnerIfMissing(owner)
        }
        struct Payload: Encodable {
            let name: String
            let privacy: Int
            let description: String
        }
        struct Body: Encodable {
            let id: String
            let data: Payload
        }
        return try await client.post("/api/playlist/edit-playlist-metadata",
                                     body: Body(id: id,
                                                data: Payload(name: trimmedName,
                                                              privacy: privacy,
                                                              description: finalDesc)),
                                     as: PlaylistMetadata.self,
                                     capability: .accountMutation)
    }

    func deletePlaylist(id: String) async throws -> PlaylistIDResponse {
        if client.isSelfHostedActive {
            _ = try await selfHostedPlaylistCall {
                try await client.delete("/api/playlists/\(id)",
                                        as: EmptyResponse.self,
                                        capability: .accountMutation)
            }
            return PlaylistIDResponse(id: id)
        }
        struct Body: Encodable { let id: String }
        return try await client.post("/api/playlist/delete-playlist",
                                     body: Body(id: id),
                                     as: PlaylistIDResponse.self,
                                     capability: .accountMutation)
    }

    func getLikedStatus(id: String) async throws -> PlaylistLikedStatus {
        try await client.get("/api/playlist/get-liked-status", query: [
            URLQueryItem(name: "id", value: id)
        ], as: PlaylistLikedStatus.self,
           capability: .accountRead)
    }

    func likePlaylist(id: String) async throws {
        struct Body: Encodable { let id: String }
        _ = try await client.post("/api/playlist/like-playlist",
                                  body: Body(id: id),
                                  as: EmptyResponse.self,
                                  capability: .accountMutation)
    }

    func removeLikePlaylist(id: String) async throws {
        struct Body: Encodable { let id: String }
        _ = try await client.post("/api/playlist/remove-like-playlist",
                                  body: Body(id: id),
                                  as: EmptyResponse.self,
                                  capability: .accountMutation)
    }

    // MARK: - 评论 / 标记状态

    /// 仅更新进度；必须同时关闭默认 starOnly 并启用 progressOnly，评分和评语由服务端保留。
    func updateReviewProgress(workId: Int, progress: String?) async throws {
        struct Body: Encodable {
            let workId: Int
            let progress: String?
            enum CodingKeys: String, CodingKey {
                case workId = "work_id"
                case progress
            }
            func encode(to encoder: Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                try container.encode(workId, forKey: .workId)
                // nil 必须写成 JSON null，不能被合成编码器省略。
                try container.encode(progress, forKey: .progress)
            }
        }
        _ = try await client.put("/api/review", body: Body(workId: workId, progress: progress),
                                 query: [URLQueryItem(name: "starOnly", value: "false"),
                                         URLQueryItem(name: "progressOnly", value: "true")],
                                 as: EmptyResponse.self,
                                 capability: .accountMutation)
    }

    /// 提交完整评论草稿，rating、reviewText、progress 必须一起传入，避免单字段编辑覆盖其他字段。
    /// starOnly 必须放在查询参数中，用户身份由 JWT 决定。
    func updateReviewFull(workId: Int,
                          rating: Int?,
                          reviewText: String?,
                          progress: String?) async throws {
        struct Body: Encodable {
            let workId: Int
            let rating: Int?
            let reviewText: String?
            let progress: String?
            enum CodingKeys: String, CodingKey {
                case workId = "work_id"
                case rating
                case reviewText = "review_text"
                case progress
            }
            func encode(to encoder: Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                try container.encode(workId, forKey: .workId)
                try container.encode(rating, forKey: .rating)
                try container.encode(reviewText, forKey: .reviewText)
                try container.encode(progress, forKey: .progress)
            }
        }
        _ = try await client.put("/api/review",
                                 body: Body(workId: workId,
                                            rating: rating,
                                            reviewText: reviewText,
                                            progress: progress),
                                 query: [URLQueryItem(name: "starOnly", value: "false")],
                                 as: EmptyResponse.self,
                                 capability: .accountMutation)
    }

    /// 删除作品的整条用户评论，包括评分、评语和进度。
    func deleteReview(workId: Int) async throws {
        _ = try await client.delete("/api/review", query: [
            URLQueryItem(name: "work_id", value: "\(workId)")
        ], as: EmptyResponse.self,
           capability: .accountMutation)
    }



}
