import Foundation

// MARK: - 实例配置

/// AList/OpenList 实例的逐实例差异。
/// 两个实测实例的线上协议相同，但媒体签名、媒体主机与路径约定各不相同，
/// 因此身份、媒体解析与路径拼接都必须由配置驱动。
struct AListInstanceProfile: Sendable, Equatable {
    let providerID: String
    let instanceID: String
    let displayName: String
    let baseURL: URL
    /// DLsite 图床基址，用于目录名含番号时补封面。
    let coverBaseURL: URL?
    /// 站点提供的缺省作品封面；不用于判断目录是否为作品。
    let fallbackCoverURL: URL?
    /// 媒体直链是否带签名；带签名时必须每次播放前重新解析。
    let mediaURLIsSigned: Bool
    /// 目录列表是否要求路径带前导斜杠。
    let requiresLeadingSlash: Bool

    var identityKey: String { "\(providerID)|\(instanceID)" }

    /// asmrmoon.com（AList V3）：`raw_url` 带 `sign`，同域 `/p/` 代理每次重签。
    static let asmrMoon = AListInstanceProfile(
        providerID: ExternalSourceID.alistProvider,
        instanceID: ExternalSourceID.alistMoonInstance,
        displayName: ExternalSourceID.displayName(for: ExternalSourceID.alistMoon),
        baseURL: URL(string: "https://asmrmoon.com")!,
        coverBaseURL: URL(string: "https://img.dlsite.jp"),
        fallbackCoverURL: URL(string: "https://asmrmoon.com/img/cover.jpeg"),
        mediaURLIsSigned: true,
        requiresLeadingSlash: false
    )

    /// asmrgay.com（OpenList v4.2.6）：`raw_url` 无签名，指向独立媒体主机。
    /// 实测该实例向匿名调用者广告写入能力，本适配器只使用 `fs/list`、`fs/get`、`fs/search`。
    static let asmrGay = AListInstanceProfile(
        providerID: ExternalSourceID.alistProvider,
        instanceID: ExternalSourceID.alistGayInstance,
        displayName: ExternalSourceID.displayName(for: ExternalSourceID.alistGay),
        baseURL: URL(string: "https://www.asmrgay.com")!,
        coverBaseURL: nil,
        fallbackCoverURL: nil,
        mediaURLIsSigned: false,
        requiresLeadingSlash: true
    )

    static let all: [AListInstanceProfile] = [.asmrMoon, .asmrGay]
}

// MARK: - 线上协议

/// AList 统一响应信封；`code != 200` 属业务错误，不按网络故障重试。
private struct AListEnvelope<T: Decodable>: Decodable {
    let code: Int
    let message: String?
    let data: T?

    private enum CodingKeys: String, CodingKey { case code, message, data }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        code = try container.decode(Int.self, forKey: .code)
        message = try container.decodeIfPresent(String.self, forKey: .message)
        // 错误响应的 data 是权限说明等独立结构，不能用成功载荷的类型先行解码。
        data = code == 200 ? try container.decodeIfPresent(T.self, forKey: .data) : nil
    }
}

/// 目录与搜索结果共用的条目结构；搜索额外带 `parent`。
private struct AListEntry: Decodable, Sendable {
    let name: String
    let parent: String?
    let size: Int?
    let isDir: Bool?
    let type: Int?
    let modified: String?

    enum CodingKeys: String, CodingKey {
        case name, parent, size, type, modified
        case isDir = "is_dir"
    }

    /// `type` 约定：1 目录、2 视频、3 音频、4 文本、5 图片。
    var isDirectory: Bool { isDir ?? (type == 1) }
    var nodeType: TrackNode.NodeType {
        if isDirectory { return .folder }
        return AListSourceProvider.nodeType(for: name, type: type)
    }

    var sourceModifiedAt: Date? {
        // Go 的零值时间表示来源没有提供修改日期，不以创建日期或子文件日期代替。
        guard let modified, !modified.isEmpty, !modified.hasPrefix("0001-01-01T00:00:00") else { return nil }
        let fractional = Date.ISO8601FormatStyle(timeZoneSeparator: .colon, includingFractionalSeconds: true)
        if let date = try? fractional.parse(modified) { return date }
        return try? Date.ISO8601FormatStyle(timeZoneSeparator: .colon).parse(modified)
    }

    /// 条目自身的完整路径；搜索结果带 `parent`，目录列表结果只有 `name`。
    func fullPath(inside directory: String?) throws -> String {
        guard !name.isEmpty, !name.utf8.contains(0x2F) else { throw ExternalSourceError.invalidResponse }
        let base = try AListPaths.checked(directory ?? parent ?? "")
        return try AListPaths.checked(base.isEmpty ? name : "\(base)/\(name)")
    }
}

private struct AListListPayload: Decodable {
    let content: [AListEntry]?
    let total: Int?

    private enum CodingKeys: String, CodingKey { case content, total }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // 空目录允许 content:null；缺少这个字段则不是有效目录响应。
        content = try container.decode([AListEntry]?.self, forKey: .content)
        total = try container.decodeIfPresent(Int.self, forKey: .total)
    }
}

private struct AListGetPayload: Decodable {
    let name: String?
    let size: Int?
    let type: Int?
    let rawURL: String?
    let signExpiresAt: String?

    enum CodingKeys: String, CodingKey {
        case name, size, type
        case rawURL = "raw_url"
        case signExpiresAt = "sign_expires_at"
    }
}

// MARK: - 路径工具

/// AList 路径规范化：身份键统一去掉前导斜杠，
/// 使带与不带斜杠的两种实例写法落到同一作品。
enum AListPaths {
    static func normalize(_ path: String) -> String {
        let bytes = path.utf8.drop(while: { $0 == 0x2F })
            .reversed().drop(while: { $0 == 0x2F }).reversed()
        return String(decoding: bytes, as: UTF8.self)
    }

    /// AList 按 ASCII 斜杠切分路径，不能让组合字符把分隔符并入一个 Swift Character。
    static func components(_ path: String, omittingEmpty: Bool = true) -> [String] {
        path.utf8.split(separator: 0x2F, omittingEmptySubsequences: omittingEmpty)
            .map { String(decoding: $0, as: UTF8.self) }
    }

    /// API 路径是原始文件名，不能 URL 解码；只拒绝会改变目录边界的组件。
    static func checked(_ path: String) throws -> String {
        let key = normalize(path)
        let components = Self.components(key, omittingEmpty: false)
        // Foundation 的 controlCharacters 同时包含 Cf，会误拒 emoji 使用的 U+200D 连接符。
        guard !key.utf8.contains(0x5C),
              !key.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }),
              key.isEmpty || components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw ExternalSourceError.invalidResponse
        }
        return key
    }

    static func contains(_ path: String, in directory: String) -> Bool {
        let candidate = Array(path.utf8)
        let parent = Array(directory.utf8)
        return parent.isEmpty || candidate == parent || candidate.starts(with: parent + [0x2F])
    }

    static func lastComponent(_ path: String) -> String {
        components(path).last ?? path
    }
}

// MARK: - Provider

/// AList/OpenList 适配器：目录浏览型来源，元数据弱，不支持按番号检索。
/// 音频、视频和附件共用文件树；`raw_url` 每次播放或预览前解析，不持久化。
final class AListSourceProvider: ExternalSourceProvider {
    static let audioExtensions: Set<String> = ["mp3", "m4a", "wav", "flac", "aac", "ogg", "opus"]
    static let videoExtensions: Set<String> = ["m3u8", "mp4", "m4v", "mov", "webm"]

    let profile: AListInstanceProfile
    let descriptor: ExternalSourceDescriptor

    private let session: URLSession
    private let dlsiteClient: ExternalDLsiteMetadataClient?
    /// 同一目录的浏览、详情与文件树共用列表，显式刷新时统一失效。
    private let directoryCache = AListDirectoryCache()

    init(profile: AListInstanceProfile, session: URLSession? = nil) {
        self.profile = profile
        self.dlsiteClient = session == nil ? ExternalDLsiteMetadataClient.shared : nil
        self.descriptor = ExternalSourceDescriptor(
            providerID: profile.providerID,
            instanceID: profile.instanceID,
            displayName: ExternalSourceID.displayName(for: profile.identityKey),
            badgeName: ExternalSourceID.badgeName(for: profile.identityKey),
            baseURL: profile.baseURL,
            capabilities: SourceCapabilities(
                canSearch: true,
                canBrowseWork: true,
                canShowCover: true,
                canPlayOnline: true,
                supportsByteRangeCache: false,
                supportsAudioEffects: true,
                supportsHistory: false,
                supportsResume: false,
                supportsDownload: false,
                canUseAsmrAccountActions: false,
                canBrowseRelatedWorks: false,
                canNavigateEntities: false,
                supportsProgressiveDownload: true,
                requiresPerPlaybackMediaResolution: profile.mediaURLIsSigned,
                requiresCustomMediaHeaders: false
            )
        )
        self.session = session ?? ExternalSourceRequestFactory.makeSession()
    }

    // MARK: - 浏览

    /// 无关键字时展示根目录，按目录层级下钻进入。
    func browse(page: Int, pageSize: Int) async throws -> ExternalSourcePage<Work> {
        try await browse(inDirectory: "", page: page, pageSize: pageSize)
    }

    /// 子目录用于下钻，当前层音频、视频及附件作为当前目录的作品内容返回。
    func browse(inDirectory rawWorkKey: String, page: Int, pageSize: Int) async throws -> ExternalSourcePage<Work> {
        guard pageSize > 0 else {
            return ExternalSourcePage(items: [], page: max(page, 1), pageSize: 1, totalCount: 0)
        }
        let key = try AListPaths.checked(rawWorkKey)
        let entries = try await directoryEntries(for: key)
        let directories = childDirectories(in: entries)
        let currentDirectoryWork: Work?
        if entries.contains(where: { !$0.isDirectory }) {
            currentDirectoryWork = await enrichWorkMetadataIfAvailable(try makeWork(rawWorkKey: key))
        } else {
            currentDirectoryWork = nil
        }
        let (start, overflow) = (max(page, 1) - 1).multipliedReportingOverflow(by: pageSize)
        guard !overflow, start < directories.count else {
            return ExternalSourcePage(items: [], page: max(page, 1), pageSize: pageSize,
                                      totalCount: directories.count,
                                      currentDirectoryWork: currentDirectoryWork)
        }
        let slice = directories[start..<(start + min(pageSize, directories.count - start))]
        let works = try slice.map {
            try makeDirectoryWork(rawWorkKey: $0.fullPath(inside: key), sourceModifiedAt: $0.sourceModifiedAt)
        }
        return ExternalSourcePage(items: works,
                                  page: max(page, 1), pageSize: pageSize,
                                  totalCount: directories.count,
                                  currentDirectoryWork: currentDirectoryWork)
    }

    /// 目录型来源的子目录作品；把作品当作容器继续下钻时使用。
    func fetchChildWorks(ref: SourceWorkRef) async throws -> [Work] {
        let key = try workKey(for: ref)
        let entries = try await directoryEntries(for: key)
        return try childDirectories(in: entries).map {
            try makeDirectoryWork(rawWorkKey: $0.fullPath(inside: key), sourceModifiedAt: $0.sourceModifiedAt)
        }
    }

    func invalidateDirectoryCache() async {
        await directoryCache.invalidate()
    }

    // MARK: - 搜索

    /// 关键字搜索目录名与文件名；AList 索引不解析番号，因此不承诺按番号精确命中。
    /// 命中文件时其所在目录即作品，与目录浏览的身份保持一致。
    func search(keyword: String, page: Int, pageSize: Int) async throws -> ExternalSourcePage<Work> {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, page > 0, pageSize > 0 else {
            return ExternalSourcePage(items: [], page: max(page, 1),
                                      pageSize: max(pageSize, 1), totalCount: 0)
        }
        let payload: AListListPayload = try await post("api/fs/search", body: [
            "keywords": trimmed,
            "page": page,
            "per_page": pageSize,
            "scope": 0
        ])
        let entries = payload.content ?? []
        guard let total = payload.total, total >= entries.count else {
            throw ExternalSourceError.malformedResponse(endpoint: "api/fs/search", field: "total")
        }
        var seen = Set<String>()
        var works: [Work] = []
        for entry in entries {
            // 站点元数据目录不是作品，混进结果会让列表出现 readme 与更新日志。
            guard !entry.isDirectory || !AListDisplayName.isMetadataDirectory(entry.name) else { continue }
            let key = entry.isDirectory
                ? try entry.fullPath(inside: nil)
                : try AListPaths.checked(entry.parent ?? "")
            guard seen.insert(ExternalSourceIdentity.keyComponent(key)).inserted else { continue }
            if entry.isDirectory {
                works.append(try makeDirectoryWork(rawWorkKey: key, sourceModifiedAt: entry.sourceModifiedAt))
            } else {
                works.append(try makeWork(rawWorkKey: key))
            }
        }
        // API 统计的是文件命中数，同目录文件会合并为一个作品，不能作为作品总数展示。
        return ExternalSourcePage(items: works, page: page, pageSize: pageSize,
                                  totalPages: Pagination.pageCount(totalCount: total, pageSize: pageSize),
                                  allowsPageSizeSelection: true)
    }

    // MARK: - 详情

    /// 目录 API 成功即为有效容器；空目录和只有附件的目录也能显示真实内容。
    func fetchWork(ref: SourceWorkRef) async throws -> Work {
        let key = try workKey(for: ref)
        _ = try await directoryEntries(for: key)
        return await enrichWorkMetadataIfAvailable(try makeWork(rawWorkKey: key))
    }

    // MARK: - 文件树

    /// 所有文件按自然序映射，保留原始文件名、类型与路径。
    func fetchTracks(ref: SourceWorkRef) async throws -> [TrackNode] {
        try await tracks(in: workKey(for: ref))
    }

    /// 子目录按需展开：只取该目录一层，子目录仍以空 `children` 返回待进一步展开。
    func fetchTracks(inDirectory rawWorkKey: String, ref: SourceWorkRef) async throws -> [TrackNode] {
        let root = try workKey(for: ref)
        let key = try AListPaths.checked(rawWorkKey)
        guard AListPaths.contains(key, in: root) else { throw ExternalSourceError.invalidResponse }
        return try await tracks(in: key)
    }

    /// 取一层目录内容，保留非音频附件；读取到真实空目录时返回空数组。
    /// 目录节点以空 `children` 表示「尚未展开」，界面据此按需请求，避免一次拉整棵树。
    private func tracks(in key: String) async throws -> [TrackNode] {
        let entries = try await directoryEntries(for: key)
        let files = entries.filter { !$0.isDirectory }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        let directories = childDirectories(in: entries, includeMetadata: true)

        var nodes: [TrackNode] = []
        for entry in directories {
            let rawPath = try entry.fullPath(inside: key)
            nodes.append(try makeNode(type: .folder, title: entry.name, hash: "dir:\(rawPath)",
                                      size: nil, children: [], mount: rawPath, sourceModifiedAt: entry.sourceModifiedAt))
        }
        for entry in files {
            // 轨道键就是该文件的完整路径：解析直链时无需再按下标反查目录，
            // 目录与附件混排也不会错位。
            let filePath = try entry.fullPath(inside: key)
            nodes.append(try makeNode(type: entry.nodeType, title: entry.name, hash: filePath,
                                      size: entry.size, children: nil, mount: filePath))
        }
        return nodes
    }

    /// 外源节点统一入口：只声明实际可得的字段，其余保持 nil。
    private func makeNode(type: TrackNode.NodeType, title: String, hash: String,
                          size: Int?, children: [TrackNode]?, mount: String,
                          sourceModifiedAt: Date? = nil) throws -> TrackNode {
        try TrackNode(
            type: type,
            title: title,
            hash: hash,
            mediaStreamUrl: nil,
            mediaDownloadUrl: nil,
            size: size,
            duration: nil,
            children: children,
            sourceTrackMount: SourceTrackMount(rawTrackKey: mount),
            sourceModifiedAt: sourceModifiedAt
        )
    }

    // MARK: - 媒体解析

    /// 播放或预览时解析该文件的直链，不在浏览目录时逐个访问媒体。
    func resolveMedia(track: SourceTrackRef) async throws -> ResolvedExternalMedia {
        let root = try workKey(for: track.work)
        let filePath = try AListPaths.checked(track.rawTrackKey)
        guard !filePath.isEmpty else { throw ExternalSourceError.mediaNotFound }
        guard !filePath.utf8.elementsEqual(root.utf8), AListPaths.contains(filePath, in: root) else {
            throw ExternalSourceError.invalidResponse
        }

        let payload: AListGetPayload = try await post("api/fs/get", body: [
            "path": apiPath(filePath),
            "password": ""
        ])
        guard let raw = payload.rawURL, let url = URL(string: raw) else {
            throw ExternalSourceError.mediaNotFound
        }
        guard url.scheme?.lowercased() == "https", url.host?.isEmpty == false,
              url.user == nil, url.password == nil else {
            // 仅接受 HTTPS 媒体地址，不引入明文 HTTP 例外。
            throw ExternalSourceError.unsupportedMedia
        }
        let kind = Self.mediaKind(for: filePath, resolvedURL: url, type: payload.type)
        return ResolvedExternalMedia(
            url: url,
            headers: [:],
            userAgent: ExternalSourceRequestFactory.userAgent,
            kind: kind,
            supportsByteRangeCache: false,
            supportsAudioEffects: kind == .progressiveAudio,
            expiresAt: Self.expiryDate(from: payload.signExpiresAt) ?? Self.expiryDate(fromSignatureOf: url)
        )
    }

    fileprivate static func nodeType(for name: String, type: Int?) -> TrackNode.NodeType {
        let fileExtension = (name as NSString).pathExtension.lowercased()
        if audioExtensions.contains(fileExtension) { return .audio }
        if videoExtensions.contains(fileExtension) { return .video }
        if ["jpg", "jpeg", "png", "gif", "webp", "bmp", "heic"].contains(fileExtension) { return .image }
        if ["txt", "md", "lrc", "vtt", "srt", "log", "csv", "json"].contains(fileExtension) { return .text }
        switch type {
        case 2: return .video
        case 3: return .audio
        case 4: return .text
        case 5: return .image
        default: return .other
        }
    }

    private static func mediaKind(for path: String, resolvedURL: URL, type: Int?) -> ExternalMediaKind {
        let fileExtension = (path as NSString).pathExtension.lowercased()
        if fileExtension == "m3u8" || resolvedURL.pathExtension.lowercased() == "m3u8" { return .hls }
        var nodeType = Self.nodeType(for: path, type: type)
        if nodeType == .other, fileExtension.isEmpty {
            nodeType = Self.nodeType(for: resolvedURL.lastPathComponent, type: nil)
        }
        switch nodeType {
        case .audio: return .progressiveAudio
        case .video: return .progressiveVideo
        default: return .file
        }
    }

    // MARK: - 内部

    private func workKey(for ref: SourceWorkRef) throws -> String {
        guard ref.descriptor.identityKey == descriptor.identityKey else {
            throw ExternalSourceError.providerUnavailable
        }
        return try AListPaths.checked(ref.rawWorkKey)
    }

    private func directoryEntries(for key: String) async throws -> [AListEntry] {
        try Task.checkCancellation()
        let entries = try await directoryCache.entries(for: key) { [self] in
            try await loadDirectoryEntries(for: key)
        }
        try Task.checkCancellation()
        return entries
    }

    /// 只翻当前目录的服务端分页，不预取任何子目录。
    private func loadDirectoryEntries(for key: String) async throws -> [AListEntry] {
        let pageSize = 200
        var page = 1
        var entries: [AListEntry] = []
        var names = Set<String>()
        while true {
            try Task.checkCancellation()
            let payload: AListListPayload = try await post("api/fs/list", body: [
                "path": apiPath(key),
                "page": page,
                "per_page": pageSize,
                "refresh": false,
                "password": ""
            ])
            let batch = payload.content ?? []
            // 重复分页无法形成可靠目录，拒绝把重复条目当作完整结果缓存。
            for entry in batch {
                _ = try entry.fullPath(inside: key)
                guard names.insert(ExternalSourceIdentity.keyComponent(entry.name)).inserted else {
                    throw ExternalSourceError.invalidResponse
                }
            }
            entries.append(contentsOf: batch)
            if let total = payload.total {
                guard total >= 0 else { throw ExternalSourceError.invalidResponse }
                if entries.count >= total { return entries }
                guard !batch.isEmpty else { throw ExternalSourceError.invalidResponse }
            } else if batch.count < pageSize {
                return entries
            }
            page += 1
        }
    }

    private func childDirectories(in entries: [AListEntry], includeMetadata: Bool = false) -> [AListEntry] {
        entries.filter(\.isDirectory)
            .filter { includeMetadata || !AListDisplayName.isMetadataDirectory($0.name) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func post<T: Decodable>(_ path: String, body: [String: Any]) async throws -> T {
        let url = descriptor.baseURL.appendingPathComponent(path)
        let data = try JSONSerialization.data(withJSONObject: body)
        let request = try ExternalSourceRequestFactory.makePOST(url, body: data, accept: "application/json")
        let (responseData, response) = try await AppNetworkSessions.shared.current(session).data(for: request)
        let status = ExternalHTTPValidator.statusCode(response)
        let contentType = ExternalHTTPValidator.header(response, name: "Content-Type")?.lowercased() ?? ""
        let isJSONAccessResponse = (status == 401 || status == 403) && contentType.hasPrefix("application/json")
        if !isJSONAccessResponse {
            try ExternalHTTPValidator.validate(response, expectedContentTypePrefix: "application/json")
        }
        try ExternalHTTPValidator.validateBodySize(responseData)

        let envelope: AListEnvelope<T>
        do {
            envelope = try JSONDecoder().decode(AListEnvelope<T>.self, from: responseData)
        } catch let error as DecodingError {
            throw Self.decodingFailure(error, endpoint: path)
        }
        if envelope.code == 401 || envelope.code == 403 {
            // 业务拒绝已经确定；只读取可选的结构化原因，不按英文错误文案猜会员等级。
            let object = try JSONSerialization.jsonObject(with: responseData) as? [String: Any]
            let details = object?["data"] as? [String: Any]
            let requirement: ExternalSourceAccessRequirement = details?["reason"] as? String == "tier"
                ? .membership : .permission
            let pagePath = AListPaths.normalize(body["path"] as? String ?? "")
            throw ExternalSourceError.accessRestricted(
                requirement: requirement,
                sourcePageURL: descriptor.baseURL.appendingPathComponent(pagePath))
        }
        if isJSONAccessResponse {
            try ExternalHTTPValidator.validate(response)
        }
        guard envelope.code == 200 else {
            throw ExternalSourceError.remoteApplicationError(code: envelope.code,
                                                             message: envelope.message ?? "")
        }
        guard let payload = envelope.data else {
            throw ExternalSourceError.malformedResponse(endpoint: path, field: "data")
        }
        return payload
    }

    private static func decodingFailure(_ error: DecodingError, endpoint: String) -> ExternalSourceError {
        let components: [String]
        switch error {
        case .keyNotFound(let key, let context):
            components = context.codingPath.map(\.stringValue) + [key.stringValue]
        case .typeMismatch(_, let context), .valueNotFound(_, let context), .dataCorrupted(let context):
            components = context.codingPath.map(\.stringValue)
        @unknown default:
            components = []
        }
        return .malformedResponse(endpoint: endpoint, field: components.isEmpty ? "JSON" : components.joined(separator: "."))
    }

    /// 请求路径按实例约定决定是否补前导斜杠；实测两个实例的约定相反。
    private func apiPath(_ normalizedKey: String) -> String {
        profile.requiresLeadingSlash ? "/\(normalizedKey)" : normalizedKey
    }

    /// 目录名即标题；独立作品封面优先，其次使用站点提供的缺省封面。
    private func makeWork(rawWorkKey: String) throws -> Work {
        let key = rawWorkKey.isEmpty ? "/" : rawWorkKey
        let raw = rawWorkKey.isEmpty ? descriptor.displayName : AListPaths.lastComponent(rawWorkKey)
        let title = AListDisplayName.presented(rawName: raw)
        let rj = ExternalRJPattern.firstMatch(in: raw)
        return try Work(
            id: 0,
            title: title,
            sourceId: rj,
            sourceType: nil,
            sourceUrl: nil,
            duration: nil,
            otherLanguageEditions: nil,
            sourceMount: SourceMountIdentity(
                providerID: profile.providerID,
                instanceID: profile.instanceID,
                rawWorkKey: key,
                catalogRJ: rj,
                sourcePageURL: descriptor.baseURL.appendingPathComponent(key),
                coverURL: coverURL(forRJ: rj) ?? profile.fallbackCoverURL,
                displayTitle: title,
                sourceBadge: descriptor.badgeName
            )
        )
    }

    private func enrichWorkMetadataIfAvailable(_ work: Work) async -> Work {
        guard let dlsiteClient,
              let rj = work.sourceMount?.catalogRJ,
              let rich = try? await dlsiteClient.richProduct(for: rj) else {
            return work
        }
        let existing = work.externalMetadata
        let resolvedTitle = rich.normalizedTitle ?? work.title
        let resolvedCircle = rich.normalizedCircleName ?? existing?.circleName
        let resolvedVAs = rich.voiceActorNames.isEmpty ? (existing?.voiceActors ?? []) : rich.voiceActorNames
        let resolvedGenres = rich.genreNames.isEmpty ? (existing?.genres ?? []) : rich.genreNames
        let merged = ExternalWorkMetadata(
            price: rich.price ?? existing?.price,
            officialPrice: rich.officialPrice ?? existing?.officialPrice,
            isOnSale: rich.isSale ?? existing?.isOnSale ?? false,
            discountRate: rich.discountRate ?? existing?.discountRate,
            releaseDate: rich.registDate ?? existing?.releaseDate,
            publishedDate: existing?.publishedDate,
            updatedDate: existing?.updatedDate,
            sourceModifiedAt: existing?.sourceModifiedAt,
            genres: resolvedGenres,
            audioChapters: existing?.audioChapters ?? [],
            categories: existing?.categories ?? [],
            creators: existing?.creators ?? [],
            circleName: resolvedCircle,
            voiceActors: resolvedVAs,
            ageRating: rich.normalizedAgeRating ?? existing?.ageRating,
            totalDurationSeconds: existing?.totalDurationSeconds,
            hasCatalogEnrichment: true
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
            circleName: resolvedCircle ?? work.circleName,
            sourceMount: mount
        ) else {
            var copy = work
            copy.externalMetadata = merged.hasContent ? merged : nil
            return copy
        }
        updated.externalMetadata = merged.hasContent ? merged : nil
        return updated
    }

    private func makeDirectoryWork(rawWorkKey: String, sourceModifiedAt: Date? = nil) throws -> Work {
        var work = try makeWork(rawWorkKey: rawWorkKey)
        work.isSourceDirectory = true
        work.externalMetadata = sourceModifiedAt.map { ExternalWorkMetadata(sourceModifiedAt: $0) }
        return work
    }

    private func coverURL(forRJ rj: String?) -> URL? {
        guard let baseURL = profile.coverBaseURL else { return nil }
        return ExternalDLsiteArtwork.coverURL(catalogRJ: rj, baseURL: baseURL)
    }

    /// 签名过期时间的容错解析：支持秒级时间戳与 ISO 字符串。
    private static func expiryDate(from raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        if let seconds = TimeInterval(raw) { return Date(timeIntervalSince1970: seconds) }
        return ISO8601DateFormatter().date(from: raw)
    }

    /// 签名字段常以 `:<unix 时间戳>` 结尾，可据此推断过期时间。
    private static func expiryDate(fromSignatureOf url: URL) -> Date? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let sign = components.queryItems?.first(where: { $0.name == "sign" })?.value,
              let separator = sign.lastIndex(of: ":") else { return nil }
        let suffix = sign[sign.index(after: separator)...]
        guard let seconds = TimeInterval(suffix), seconds > 0 else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }
}

// MARK: - 目录缓存

/// 合并同一目录的并发读取；刷新取消旧请求，旧响应不得重新写回缓存。
private actor AListDirectoryCache {
    private struct PendingLoad {
        let id: UUID
        let task: Task<[AListEntry], Error>
    }

    private var storage: [String: [AListEntry]] = [:]
    private var pending: [String: PendingLoad] = [:]
    private var generation: UInt64 = 0

    func entries(for path: String,
                 load: @escaping @Sendable () async throws -> [AListEntry]) async throws -> [AListEntry] {
        let key = ExternalSourceIdentity.keyComponent(path)
        if let entries = storage[key] { return entries }
        let request: PendingLoad
        if let existing = pending[key] {
            request = existing
        } else {
            request = PendingLoad(id: UUID(), task: Task { try await load() })
            pending[key] = request
        }
        let requestedGeneration = generation
        do {
            let entries = try await request.task.value
            guard requestedGeneration == generation else { throw CancellationError() }
            storage[key] = entries
            if pending[key]?.id == request.id { pending[key] = nil }
            return entries
        } catch {
            if pending[key]?.id == request.id { pending[key] = nil }
            throw error
        }
    }

    func invalidate() {
        generation &+= 1
        storage.removeAll()
        for request in pending.values { request.task.cancel() }
        pending.removeAll()
    }
}
