import Foundation

/// 账户资料，兼容官方与自建服务的可选字段差异。
/// 登录与恢复完成后通过 `isValid` 校验用户名，避免将不完整响应视为有效账户。
struct AccountUser: Codable, Equatable, Sendable {
    let loggedIn: Bool
    let name: String
    let email: String?
    let group: String
    let recommenderUuid: String?

    enum CodingKeys: String, CodingKey {
        case loggedIn, name, email, group
        case recommenderUuid = "recommenderUuid"
    }

    /// 兼容缺失的可选资料；缺失用户名解码为空，由 `isValid` 拒绝。
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? ""
        // loggedIn 缺失时：出现在 auth 响应的 user 视为已登录
        loggedIn = (try? c.decodeIfPresent(Bool.self, forKey: .loggedIn)) ?? true
        email = try? c.decodeIfPresent(String.self, forKey: .email)
        group = (try? c.decodeIfPresent(String.self, forKey: .group)) ?? "user"
        recommenderUuid = try? c.decodeIfPresent(String.self, forKey: .recommenderUuid)
    }

    init(loggedIn: Bool,
         name: String,
         email: String?,
         group: String,
         recommenderUuid: String?) {
        self.loggedIn = loggedIn
        self.name = name
        self.email = email
        self.group = group
        self.recommenderUuid = recommenderUuid
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(loggedIn, forKey: .loggedIn)
        try c.encode(name, forKey: .name)
        try c.encodeIfPresent(email, forKey: .email)
        try c.encode(group, forKey: .group)
        try c.encodeIfPresent(recommenderUuid, forKey: .recommenderUuid)
    }

    /// 校验可展示的用户名；登录状态与令牌由响应层另外验证。
    var isValid: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// 自建服务器在登录或 `/api/auth/me` 中声明的可选能力集；未返回时视为标准 Kikoeru。
struct SelfHostedCapabilitiesPayload: Codable, Equatable, Hashable, Sendable {
    let directories: Bool?
    let directoryLabel: String?
    let advancedSearchNamespaces: [String]?
    let supportsExcludeSearch: Bool?

    init(
        directories: Bool? = nil,
        directoryLabel: String? = nil,
        advancedSearchNamespaces: [String]? = nil,
        supportsExcludeSearch: Bool? = nil
    ) {
        self.directories = directories
        self.directoryLabel = directoryLabel
        self.advancedSearchNamespaces = advancedSearchNamespaces
        self.supportsExcludeSearch = supportsExcludeSearch
    }
}

/// `POST /api/auth/me` 登录响应。`token` 必须非空，否则解码失败。
struct LoginResponse: Decodable, Equatable {
    let token: String
    let user: AccountUser
    let capabilities: SelfHostedCapabilitiesPayload?

    enum CodingKeys: String, CodingKey {
        case token, user, capabilities
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let raw = (try? c.decodeIfPresent(String.self, forKey: .token)) ?? ""
        guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath,
                      debugDescription: "登录响应缺少有效 token"))
        }
        token = raw
        user = try c.decode(AccountUser.self, forKey: .user)
        capabilities = try? c.decodeIfPresent(SelfHostedCapabilitiesPayload.self, forKey: .capabilities)
    }

    /// 是否同时具有有效令牌、已登录状态和非空用户名。
    var isValid: Bool {
        token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            && user.loggedIn
            && user.isValid
    }
}

/// `GET /api/auth/me` 会话恢复响应。
struct AuthMeResponse: Decodable, Equatable {
    let auth: Bool
    let user: AccountUser
    let reg: Bool?
    let capabilities: SelfHostedCapabilitiesPayload?

    enum CodingKeys: String, CodingKey {
        case auth, user, reg, capabilities
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // auth 缺失视为 true（2xx 成功语境）
        auth = (try? c.decodeIfPresent(Bool.self, forKey: .auth)) ?? true
        user = try c.decode(AccountUser.self, forKey: .user)
        reg = try? c.decodeIfPresent(Bool.self, forKey: .reg)
        capabilities = try? c.decodeIfPresent(SelfHostedCapabilitiesPayload.self, forKey: .capabilities)
    }

    /// 是否满足恢复会话所需的认证状态与用户资料条件。
    var isValid: Bool {
        auth && user.loggedIn && user.isValid
    }
}

// MARK: - 服务器能力

/// 官方与自建服务器的类型标识。
enum ServerKind: String, CaseIterable {
    case officialAsmrOne
    case selfHostedKikoeru
}

/// 服务器支持的功能集合，供客户端选择可用操作。
struct ServerCapabilities: Equatable {
    let kind: ServerKind
    let extendedUserProfile: Bool
    let playlists: Bool
    let systemLikedPlaylist: Bool
    let recommender: Bool
    let cloudPlaybackHistory: Bool
    let adminFeatures: Bool

    static let official = ServerCapabilities(
        kind: .officialAsmrOne,
        extendedUserProfile: true,
        playlists: true,
        systemLikedPlaylist: true,
        recommender: true,
        cloudPlaybackHistory: false,
        adminFeatures: false
    )

    static let selfHostedKikoeru = ServerCapabilities(
        kind: .selfHostedKikoeru,
        extendedUserProfile: false,
        playlists: true,
        systemLikedPlaylist: false,
        recommender: false,
        cloudPlaybackHistory: true,
        adminFeatures: true
    )
}
