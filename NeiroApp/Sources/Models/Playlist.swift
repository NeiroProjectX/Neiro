import Foundation

// MARK: - 播放列表摘要

/// 解码播放列表摘要，并兼容服务端可选字段。
/// `id` 与 `name` 必须存在且类型正确；缺失或格式错误时解码失败。
struct PlaylistSummary: Codable, Identifiable, Equatable, Hashable {
    let id: String
    let name: String
    let description: String?
    let privacy: Int?
    let locale: String?
    let worksCount: Int?
    let latestWorkID: Int?
    let mainCoverUrl: String?
    let userName: String?
    let playbackCount: Int?
    let createdAt: String?
    let updatedAt: String?
    let coverType: String?
    let coverVersion: String?

    enum CodingKeys: String, CodingKey {
        case id, name, description, privacy, locale
        case worksCount = "works_count"
        case camelWorkCount = "workCount"
        case latestWorkID
        case coverWorkId
        case mainCoverUrl
        case userName = "user_name"
        case playbackCount = "playback_count"
        case createdAt = "created_at"
        case camelCreatedAt = "createdAt"
        case updatedAt = "updated_at"
        case camelUpdatedAt = "updatedAt"
        case coverType
        case coverVersion
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let strID = try? c.decode(String.self, forKey: .id) {
            id = strID
        } else {
            let intID = try c.decode(Int.self, forKey: .id)
            id = String(intID)
        }
        name = try c.decode(String.self, forKey: .name)
        description = try? c.decodeIfPresent(String.self, forKey: .description)
        privacy = try? c.decodeIfPresent(Int.self, forKey: .privacy)
        locale = try? c.decodeIfPresent(String.self, forKey: .locale)
        worksCount = (try? c.decodeIfPresent(Int.self, forKey: .worksCount))
            ?? (try? c.decodeIfPresent(Int.self, forKey: .camelWorkCount))
        // 兼容服务端以数字或字符串返回的作品 ID（asmr.one `latestWorkID` / Kikoeru `coverWorkId`）。
        if let n = try? c.decodeIfPresent(Int.self, forKey: .latestWorkID) {
            latestWorkID = n
        } else if let s = try? c.decodeIfPresent(String.self, forKey: .latestWorkID),
                  let n = Int(s) {
            latestWorkID = n
        } else if let n = try? c.decodeIfPresent(Int.self, forKey: .coverWorkId) {
            latestWorkID = n
        } else if let s = try? c.decodeIfPresent(String.self, forKey: .coverWorkId),
                  let n = Int(s) {
            latestWorkID = n
        } else {
            latestWorkID = nil
        }
        mainCoverUrl = try? c.decodeIfPresent(String.self, forKey: .mainCoverUrl)
        userName = try? c.decodeIfPresent(String.self, forKey: .userName)
        playbackCount = try? c.decodeIfPresent(Int.self, forKey: .playbackCount)
        createdAt = (try? c.decodeIfPresent(String.self, forKey: .createdAt))
            ?? (try? c.decodeIfPresent(String.self, forKey: .camelCreatedAt))
        updatedAt = (try? c.decodeIfPresent(String.self, forKey: .updatedAt))
            ?? (try? c.decodeIfPresent(String.self, forKey: .camelUpdatedAt))
        coverType = try? c.decodeIfPresent(String.self, forKey: .coverType)
        coverVersion = try? c.decodeIfPresent(String.self, forKey: .coverVersion)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encodeIfPresent(description, forKey: .description)
        try c.encodeIfPresent(privacy, forKey: .privacy)
        try c.encodeIfPresent(locale, forKey: .locale)
        try c.encodeIfPresent(worksCount, forKey: .worksCount)
        try c.encodeIfPresent(latestWorkID, forKey: .latestWorkID)
        try c.encodeIfPresent(mainCoverUrl, forKey: .mainCoverUrl)
        try c.encodeIfPresent(userName, forKey: .userName)
        try c.encodeIfPresent(playbackCount, forKey: .playbackCount)
        try c.encodeIfPresent(createdAt, forKey: .createdAt)
        try c.encodeIfPresent(updatedAt, forKey: .updatedAt)
        try c.encodeIfPresent(coverType, forKey: .coverType)
        try c.encodeIfPresent(coverVersion, forKey: .coverVersion)
    }

    init(id: String, name: String, description: String? = nil, privacy: Int? = nil,
         locale: String? = nil, worksCount: Int? = nil, latestWorkID: Int? = nil,
         mainCoverUrl: String? = nil, userName: String? = nil, playbackCount: Int? = nil,
         createdAt: String? = nil, updatedAt: String? = nil,
         coverType: String? = nil, coverVersion: String? = nil) {
        self.id = id
        self.name = name
        self.description = description
        self.privacy = privacy
        self.locale = locale
        self.worksCount = worksCount
        self.latestWorkID = latestWorkID
        self.mainCoverUrl = mainCoverUrl
        self.userName = userName
        self.playbackCount = playbackCount
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.coverType = coverType
        self.coverVersion = coverVersion
    }

    /// 为不显式回传 `user_name` 的自建 Kikoeru 播放列表补齐所属用户名，便于所有权与管理按钮判定。
    func withOwnerIfMissing(_ owner: String?) -> PlaylistSummary {
        let existing = userName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard existing.isEmpty, let owner, !owner.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return self
        }
        return PlaylistSummary(
            id: id,
            name: name,
            description: description,
            privacy: privacy,
            locale: locale,
            worksCount: worksCount,
            latestWorkID: latestWorkID,
            mainCoverUrl: mainCoverUrl,
            userName: owner.trimmingCharacters(in: .whitespacesAndNewlines),
            playbackCount: playbackCount,
            createdAt: createdAt,
            updatedAt: updatedAt,
            coverType: coverType,
            coverVersion: coverVersion
        )
    }

    // MARK: - 权限与展示

    /// 系统列表由名称前缀识别，编辑和删除资格由下方权限方法限制。
    var isSystemPlaylist: Bool { name.hasPrefix("__SYS_PLAYLIST_") }

    /// 判断列表所有者，供界面控制操作入口。
    /// 服务端 403 仍是最终权限边界，此判断仅用于 UI 可操作性。
    func isOwned(by userName: String) -> Bool {
        let mine = self.userName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return !mine.isEmpty && mine == userName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var displayName: String {
        switch name {
        case "__SYS_PLAYLIST_LIKED": return "我喜欢的"
        case "__SYS_PLAYLIST_MARKED": return "我的标记"
        default: return name
        }
    }

    /// 标记列表允许管理作品，但仍不能改名或删除；喜欢列表由用户库服务处理。
    func canManageWorks(by userName: String) -> Bool {
        isOwned(by: userName) && (!isSystemPlaylist || name == "__SYS_PLAYLIST_MARKED")
    }

    /// 判断元数据编辑资格；最终授权由服务端决定。
    func canEditMetadata(by userName: String) -> Bool {
        !isSystemPlaylist && isOwned(by: userName)
    }

    /// 判断删除资格；最终授权由服务端决定。
    func canDelete(by userName: String) -> Bool {
        !isSystemPlaylist && isOwned(by: userName)
    }

    // MARK: - 分享与隐私

    /// 仅公开或已知链接可见的列表允许分享；缺失隐私字段时按私有处理。
    var isShareable: Bool { (privacy ?? 0) >= 1 }

    var isPrivate: Bool { (privacy ?? 0) == 0 }

    /// 不含分页参数的播放列表分享地址；自建服务器使用对应站点基址，主站使用 asmr.one。
    var shareURL: URL? { shareURL(baseURL: nil) }

    func shareURL(baseURL: URL?) -> URL? {
        let base = baseURL ?? URL(string: "https://www.asmr.one")!
        var components = URLComponents(url: base.appendingPathComponent("playlist"), resolvingAgainstBaseURL: false)
        components?.queryItems = [URLQueryItem(name: "id", value: id)]
        return components?.url
    }
}

// MARK: - 播放列表列表响应

/// 解码播放列表接口的结果，并兼容其分页字段 `page` 与 `currentPage`。
/// 独立使用 `PlaylistPagination`，避免改变作品接口分页模型的严格解码规则。
struct PlaylistsResponse: Codable, Equatable {
    let playlists: [PlaylistSummary]
    let pagination: PlaylistPagination
}

/// 播放列表分页模型，兼容服务端使用的 `page` 和 `currentPage` 字段。
struct PlaylistPagination: Codable, Equatable {
    let currentPage: Int
    let pageSize: Int
    let totalCount: Int

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: AnyCodingKey.self)
        currentPage = try c.decodeIfPresent(Int.self, forKey: .key("page"))
            ?? c.decodeIfPresent(Int.self, forKey: .key("currentPage")) ?? 1
        pageSize = try c.decodeIfPresent(Int.self, forKey: .key("pageSize")) ?? 20
        totalCount = try c.decodeIfPresent(Int.self, forKey: .key("totalCount")) ?? 0
        try APINumericBounds.validatePagination(page: currentPage, size: pageSize,
                                                count: totalCount, path: decoder.codingPath)
    }

    init(currentPage: Int, pageSize: Int, totalCount: Int) {
        self.currentPage = currentPage
        self.pageSize = pageSize
        self.totalCount = totalCount
    }

    var hasNextPage: Bool { currentPage > 0 && currentPage < totalPages }
    var totalPages: Int { Pagination.pageCount(totalCount: totalCount, pageSize: pageSize) }
}

/// 解码播放列表中的作品及其分页信息。
struct PlaylistWorksResponse: Codable, Equatable {
    let works: [Work]
    let pagination: PlaylistPagination
}

// MARK: - 播放列表详情 metadata

/// 播放列表详情沿用摘要的解码契约。
typealias PlaylistMetadata = PlaylistSummary

// MARK: - 创建播放列表响应

/// 解码创建播放列表的响应，兼容直接对象和 `{playlist: ...}` 包装形式。
/// 新列表的 `id` 必须是非空字符串；缺失时解码失败，不生成本地标识。
struct CreatePlaylistResponse: Decodable, Equatable {
    let id: String
    let name: String?

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: AnyCodingKey.self)
        let inner: KeyedDecodingContainer<AnyCodingKey>
        if let wrapped = try? c.nestedContainer(keyedBy: AnyCodingKey.self, forKey: .key("playlist")),
           ((try? wrapped.decode(String.self, forKey: .key("id"))) != nil
            || (try? wrapped.decode(Int.self, forKey: .key("id"))) != nil) {
            inner = wrapped
        } else {
            inner = c
        }
        let decodedID: String?
        if let s = try? inner.decode(String.self, forKey: .key("id")) {
            decodedID = s
        } else if let n = try? inner.decode(Int.self, forKey: .key("id")) {
            decodedID = String(n)
        } else {
            decodedID = nil
        }
        guard let uid = decodedID, !uid.isEmpty else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath,
                      debugDescription: "create-playlist 响应缺少非空 id"))
        }
        id = uid
        name = try? inner.decodeIfPresent(String.self, forKey: .key("name"))
    }

    init(id: String, name: String? = nil) {
        self.id = id
        self.name = name
    }
}

// MARK: - 编辑、删除与关注响应

/// 删除接口返回的列表标识；缺失或类型错误时解码失败。
struct PlaylistIDResponse: Decodable, Equatable {
    let id: String

    enum CodingKeys: String, CodingKey {
        case id
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let strID = try? c.decode(String.self, forKey: .id) {
            id = strID
        } else {
            id = String(try c.decode(Int.self, forKey: .id))
        }
    }

    init(id: String) {
        self.id = id
    }
}

/// Number178 / 现代 Kikoeru `GET /api/playlists` 响应结构。
struct SelfHostedPlaylistsResponse: Decodable {
    let playlists: [SelfHostedPlaylistRecord]
}

struct SelfHostedPlaylistRecord: Decodable {
    let summary: PlaylistSummary
    let containsWork: Bool?

    init(from decoder: Decoder) throws {
        summary = try PlaylistSummary(from: decoder)
        let c = try decoder.container(keyedBy: AnyCodingKey.self)
        if let b = try? c.decodeIfPresent(Bool.self, forKey: .key("containsWork")) {
            containsWork = b
        } else if let n = try? c.decodeIfPresent(Int.self, forKey: .key("containsWork")) {
            containsWork = n != 0
        } else {
            containsWork = nil
        }
    }
}

/// 现代 Kikoeru `GET /api/playlists/:id` 与 `PUT /api/playlists/:id` 响应包装。
struct SelfHostedPlaylistEnvelope: Decodable {
    let playlist: PlaylistSummary
}

struct SelfHostedPlaylistDetailResponse: Decodable {
    let playlist: PlaylistSummary
    let works: [Work]
    let totalCount: Int?
}

/// `/api/playlist/get-liked-status` 响应：`{id, liked}`。
/// `id` 与 `liked` 必须存在且类型正确；解码失败时不默认未关注，避免显示错误状态。
struct PlaylistLikedStatus: Decodable, Equatable {
    let id: String
    let liked: Bool

    enum CodingKeys: String, CodingKey {
        case id, liked
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        liked = try c.decode(Bool.self, forKey: .liked)
    }

    init(id: String, liked: Bool) {
        self.id = id
        self.liked = liked
    }
}

// MARK: - 作品在播放列表中的存在状态

/// `/api/playlist/get-work-exist-status-in-my-playlists?workID=<id>&version=2` 响应。
/// 服务端以单数 `exist` 表示作品是否在列表中；该字段严格解码，避免将协议差异误判为未加入。
struct WorkPlaylistMembershipResponse: Decodable, Equatable {
    let playlists: [PlaylistMembershipEntry]
    let pagination: PlaylistPagination
}

/// 解码作品所属列表条目；`id`、`name` 与 `exist` 均为必需字段。
struct PlaylistMembershipEntry: Decodable, Equatable {
    let id: String
    let name: String
    let exist: Bool

    enum CodingKeys: String, CodingKey {
        case id, name, exist
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        exist = try c.decode(Bool.self, forKey: .exist)
    }

    init(id: String, name: String, exist: Bool) {
        self.id = id
        self.name = name
        self.exist = exist
    }
}

// MARK: - 任意字符串 CodingKey

/// 兼容服务端字段别名与可选包装层的动态 CodingKey。
struct AnyCodingKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
    static func key(_ s: String) -> AnyCodingKey { AnyCodingKey(stringValue: s)! }
}
