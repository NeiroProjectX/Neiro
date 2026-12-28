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
    /// 同一后端的备选镜像基址；按顺序与 `baseURL` 组成轮换列表。
    let mirrorBaseURLs: [URL]
    /// DLsite 图床基址，用于目录名含番号时补封面。
    let coverBaseURL: URL?
    /// 站点提供的缺省作品封面；不用于判断目录是否为作品。
    let fallbackCoverURL: URL?
    /// 媒体直链是否带签名；带签名时必须每次播放前重新解析。
    let mediaURLIsSigned: Bool
    /// 目录列表是否要求路径带前导斜杠。
    let requiresLeadingSlash: Bool
    /// 接口 POST 请求所需的自定义请求头（例如按实例附带 Origin / Referer）。
    let requestHeaders: [String: String]
    /// 媒体直链请求头（例如音频流防盗链所需 Referer）。
    let mediaHeaders: [String: String]
    /// 目录内文件是否按 `[YYYY-MM-DD]` 前导日期倒序排列。
    let sortsFilesByNewestDate: Bool
    /// 是否剥离录播文件名的前导日期与频道水印。
    let stripsArchiveTrackAffixes: Bool
    /// 是否允许进目录时在后台并发探测音轨时长；限流严厉的站点可关闭以保留起播配额。
    let allowsBackgroundDurationProbe: Bool

    init(providerID: String,
         instanceID: String,
         displayName: String,
         baseURL: URL,
         mirrorBaseURLs: [URL] = [],
         coverBaseURL: URL?,
         fallbackCoverURL: URL?,
         mediaURLIsSigned: Bool,
         requiresLeadingSlash: Bool,
         requestHeaders: [String: String] = [:],
         mediaHeaders: [String: String] = [:],
         sortsFilesByNewestDate: Bool = false,
         stripsArchiveTrackAffixes: Bool = false,
         allowsBackgroundDurationProbe: Bool = true) {
        self.providerID = providerID
        self.instanceID = instanceID
        self.displayName = displayName
        self.baseURL = baseURL
        self.mirrorBaseURLs = mirrorBaseURLs
        self.coverBaseURL = coverBaseURL
        self.fallbackCoverURL = fallbackCoverURL
        self.mediaURLIsSigned = mediaURLIsSigned
        self.requiresLeadingSlash = requiresLeadingSlash
        self.requestHeaders = requestHeaders
        self.mediaHeaders = mediaHeaders
        self.sortsFilesByNewestDate = sortsFilesByNewestDate
        self.stripsArchiveTrackAffixes = stripsArchiveTrackAffixes
        self.allowsBackgroundDurationProbe = allowsBackgroundDurationProbe
    }

    var identityKey: String { "\(providerID)|\(instanceID)" }

    /// 去重后的 HTTPS 候选域名列表（主基址优先，依次接镜像基址）。
    var candidateBaseURLs: [URL] {
        var seen: Set<String> = []
        var result: [URL] = []
        for url in [baseURL] + mirrorBaseURLs {
            guard url.scheme?.lowercased() == "https",
                  let host = url.host?.lowercased(), !host.isEmpty else { continue }
            let key = "\(host):\(url.port ?? 443)"
            if seen.insert(key).inserted {
                result.append(url)
            }
        }
        return result.isEmpty ? [baseURL] : result
    }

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
        mirrorBaseURLs: [
            URL(string: "https://asmr.gay")!,
            URL(string: "https://www.asmr.pw")!,
            URL(string: "https://www.asmr.date")!,
            URL(string: "https://www.asmrgay.net")!,
        ],
        coverBaseURL: nil,
        fallbackCoverURL: nil,
        mediaURLIsSigned: false,
        requiresLeadingSlash: true
    )

    /// rainyasmr.com（OpenList）：接口与 `/p/` 音频流均受来源头校验保护，封面使用本地裁切资源。
    static let rainyAsmr = AListInstanceProfile(
        providerID: ExternalSourceID.alistProvider,
        instanceID: ExternalSourceID.alistRainyAsmrInstance,
        displayName: ExternalSourceID.displayName(for: ExternalSourceID.alistRainyAsmr),
        baseURL: URL(string: "https://www.rainyasmr.com")!,
        coverBaseURL: nil,
        fallbackCoverURL: nil,
        mediaURLIsSigned: true,
        requiresLeadingSlash: true,
        requestHeaders: [
            "Origin": "https://www.rainyasmr.com",
            "Referer": "https://www.rainyasmr.com/"
        ],
        mediaHeaders: [
            "Referer": "https://www.rainyasmr.com/"
        ],
        sortsFilesByNewestDate: true,
        stripsArchiveTrackAffixes: true,
        allowsBackgroundDurationProbe: false
    )

    static let all: [AListInstanceProfile] = [.asmrMoon, .asmrGay, .rainyAsmr]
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
    let sign: String?
    let signExpiresAt: String?

    enum CodingKeys: String, CodingKey {
        case name, size, type, sign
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
    static let audioExtensions: Set<String> = ["mp3", "m4a", "wav", "flac", "aac", "ogg", "opus", "alac", "aiff", "aif"]
    static let videoExtensions: Set<String> = ["m3u8", "mp4", "m4v", "mov", "webm"]
    /// 多镜像轮换期间单次探测预算，避免失效域名长时间阻塞切向可用镜像。
    private static let mirrorFailoverTimeout: TimeInterval = 8
    private static let durationProbeConcurrency = 2
    /// 单次按页或详情补全的探测数量上限，避免大目录触发过多并发请求。
    private static let maximumDurationProbesPerBatch = 40

    let profile: AListInstanceProfile
    let descriptor: ExternalSourceDescriptor

    private let session: URLSession
    private let dlsiteClient: ExternalDLsiteMetadataClient?
    /// 同一目录的浏览、详情与文件树共用列表，显式刷新时统一失效。
    private let directoryCache = AListDirectoryCache()
    /// 缓存已探测出的单轨时长，避免分页回翻或重复进目录重新发 Range 请求。
    private let durationCache = AListDurationCache()
    /// 维护多镜像实例的活动域名索引，请求失败时自动轮换至下一可用镜像。
    private let mirrorPool: AListMirrorPool

    init(profile: AListInstanceProfile, session: URLSession? = nil) {
        self.profile = profile
        self.mirrorPool = AListMirrorPool(candidates: profile.candidateBaseURLs)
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
                requiresCustomMediaHeaders: !profile.mediaHeaders.isEmpty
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
        let activeBaseURL = await mirrorPool.currentBaseURL
        let directories = childDirectories(in: entries)
        let currentDirectoryWork: Work?
        if entries.contains(where: { !$0.isDirectory }) {
            currentDirectoryWork = await enrichWorkMetadataIfAvailable(try makeWork(rawWorkKey: key, baseURL: activeBaseURL))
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
            try makeDirectoryWork(rawWorkKey: $0.fullPath(inside: key),
                                  sourceModifiedAt: $0.sourceModifiedAt,
                                  baseURL: activeBaseURL)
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
        let activeBaseURL = await mirrorPool.currentBaseURL
        return try childDirectories(in: entries).map {
            try makeDirectoryWork(rawWorkKey: $0.fullPath(inside: key),
                                  sourceModifiedAt: $0.sourceModifiedAt,
                                  baseURL: activeBaseURL)
        }
    }

    func invalidateDirectoryCache() async {
        await directoryCache.invalidate()
        await durationCache.invalidate()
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
        let activeBaseURL = await mirrorPool.currentBaseURL
        var seen = Set<String>()
        var works: [Work] = []
        for entry in entries {
            // 站点元数据目录不是作品，混进结果会让列表出现 readme 与更新日志。
            guard !entry.isDirectory || !AListDisplayName.isMetadataDirectory(entry.name) else { continue }
            let key = entry.isDirectory
                ? try entry.fullPath(inside: nil)
                : try AListPaths.checked(entry.parent ?? "")
            guard seen.insert(ExternalSourceIdentity.keyComponent(key)).inserted else { continue }
            if entry.isDirectory || (!key.isEmpty && key != "/") {
                works.append(try makeDirectoryWork(
                    rawWorkKey: key,
                    sourceModifiedAt: entry.isDirectory ? entry.sourceModifiedAt : nil,
                    baseURL: activeBaseURL
                ))
            } else {
                works.append(try makeWork(rawWorkKey: key, baseURL: activeBaseURL))
            }
        }
        // 部分实例搜索接口忽略 per_page 返回全量命中时，按页边界本地切片避免单页一次展开过多条目。
        let pagedWorks: [Work]
        if entries.count > pageSize, works.count > pageSize {
            let start = (entries.count == total) ? (page - 1) * pageSize : 0
            if start < works.count {
                let end = min(works.count, start + pageSize)
                pagedWorks = Array(works[start..<end])
            } else {
                pagedWorks = []
            }
        } else {
            pagedWorks = works
        }
        // API 统计的是文件命中数，同目录文件会合并为一个作品，不能作为作品总数展示。
        return ExternalSourcePage(items: pagedWorks, page: page, pageSize: pageSize,
                                  totalPages: Pagination.pageCount(totalCount: total, pageSize: pageSize),
                                  allowsPageSizeSelection: true)
    }

    // MARK: - 详情

    /// 目录 API 成功即为有效容器；空目录和只有附件的目录也能显示真实内容。
    func fetchWork(ref: SourceWorkRef) async throws -> Work {
        let key = try workKey(for: ref)
        _ = try await directoryEntries(for: key)
        let activeBaseURL = await mirrorPool.currentBaseURL
        let baseWork = try makeWork(rawWorkKey: key, baseURL: activeBaseURL)
        let enriched = await enrichWorkMetadataIfAvailable(baseWork)
        if let mount = enriched.sourceMount,
           mount.coverURL == nil,
           let rj = mount.catalogRJ,
           let dlsiteCover = ExternalDLsiteArtwork.coverURL(catalogRJ: rj) {
            let updatedMount = SourceMountIdentity(
                providerID: mount.providerID,
                instanceID: mount.instanceID,
                rawWorkKey: mount.rawWorkKey,
                catalogRJ: mount.catalogRJ,
                sourcePageURL: mount.sourcePageURL,
                coverURL: dlsiteCover,
                displayTitle: mount.displayTitle,
                sourceBadge: mount.sourceBadge
            )
            if var copy = try? Work(
                id: enriched.id,
                title: enriched.title,
                sourceId: enriched.sourceId,
                sourceType: enriched.sourceType,
                sourceUrl: enriched.sourceUrl,
                duration: enriched.duration.map(Double.init),
                otherLanguageEditions: enriched.otherLanguageEditions,
                circleName: enriched.circleName,
                sourceMount: updatedMount
            ) {
                copy.externalMetadata = enriched.externalMetadata
                copy.isSourceDirectory = enriched.isSourceDirectory
                return copy
            }
        }
        return enriched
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
            .sorted {
                if profile.sortsFilesByNewestDate {
                    return Self.compareFilesNewestFirst($0, $1)
                }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
        let directories = childDirectories(in: entries, includeMetadata: true)

        var nodes: [TrackNode] = []
        for entry in directories {
            let rawPath = try entry.fullPath(inside: key)
            nodes.append(try makeNode(type: .folder, title: entry.name, hash: "dir:\(rawPath)",
                                      size: nil, children: [], mount: rawPath, sourceModifiedAt: entry.sourceModifiedAt))
        }
        for entry in files {
            // 轨道键保持原始完整路径，展示标题可按实例规则剥离前缀日期与水印。
            let filePath = try entry.fullPath(inside: key)
            let displayTitle = profile.stripsArchiveTrackAffixes
                ? AListDisplayName.cleanedArchiveTrackTitle(rawName: entry.name)
                : entry.name
            nodes.append(try makeNode(type: entry.nodeType, title: displayTitle, hash: filePath,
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

    /// 按需探测音视频轨时长并复用本地缓存；以有限并发请求降低列表首屏等待开销。
    func enrichTracks(_ tracks: [TrackNode], ref: SourceWorkRef) async -> [TrackNode] {
        guard profile.allowsBackgroundDurationProbe,
              !tracks.isEmpty,
              ref.descriptor.identityKey == descriptor.identityKey else { return tracks }
        var updated = tracks
        var pendingIndices: [Int] = []
        for index in updated.indices {
            let node = updated[index]
            guard !node.isFolder,
                  node.isAudio || node.fileExtension == "m3u8",
                  (node.duration ?? 0) <= 0,
                  ExternalAudioDurationParser.supportsExtension(node.fileExtension),
                  let rawKey = node.sourceTrackMount?.rawTrackKey,
                  !rawKey.isEmpty else {
                continue
            }
            let cacheKey = Self.durationCacheKey(rawTrackKey: rawKey, size: node.size)
            if let cachedDuration = await durationCache.duration(for: cacheKey) {
                if let patched = Self.nodeWithDuration(node, duration: cachedDuration) {
                    updated[index] = patched
                }
            } else {
                pendingIndices.append(index)
            }
        }
        guard !pendingIndices.isEmpty else { return updated }
        let limitedIndices = Array(pendingIndices.prefix(Self.maximumDurationProbesPerBatch))

        await withTaskGroup(of: (Int, Double?).self) { group in
            var iterator = limitedIndices.makeIterator()
            for _ in 0..<Self.durationProbeConcurrency {
                guard !Task.isCancelled else { break }
                if let idx = iterator.next() {
                    let node = updated[idx]
                    group.addTask {
                        (idx, await self.probeDuration(for: node, ref: ref))
                    }
                }
            }
            for await (idx, probedDuration) in group {
                if Task.isCancelled {
                    group.cancelAll()
                    break
                }
                if let probedDuration, probedDuration > 0,
                   let patched = Self.nodeWithDuration(updated[idx], duration: probedDuration) {
                    updated[idx] = patched
                }
                if let next = iterator.next() {
                    let node = updated[next]
                    group.addTask {
                        (next, await self.probeDuration(for: node, ref: ref))
                    }
                }
            }
        }
        return updated
    }

    private func probeDuration(for node: TrackNode, ref: SourceWorkRef) async -> Double? {
        guard !Task.isCancelled,
              let rawKey = node.sourceTrackMount?.rawTrackKey,
              !rawKey.isEmpty else {
            return nil
        }
        let cacheKey = Self.durationCacheKey(rawTrackKey: rawKey, size: node.size)
        if let cached = await durationCache.duration(for: cacheKey) {
            return cached
        }
        let media: ResolvedExternalMedia
        do {
            media = try await resolveMedia(track: SourceTrackRef(work: ref, rawTrackKey: rawKey))
        } catch {
            return nil
        }
        guard !Task.isCancelled,
              let activeSession = try? AppNetworkSessions.shared.current(session) else {
            return nil
        }
        let probed = await ExternalAudioDurationParser.probeDuration(
            for: media.url,
            fileExtension: node.fileExtension,
            fileSize: node.size,
            headers: media.headers,
            session: activeSession
        )
        if let probed, probed.isFinite, probed > 0 {
            await durationCache.store(probed, for: cacheKey)
            return probed
        }
        return nil
    }

    private static func durationCacheKey(rawTrackKey: String, size: Int?) -> String {
        "\(ExternalSourceIdentity.keyComponent(rawTrackKey))|\(size ?? -1)"
    }

    private static func nodeWithDuration(_ node: TrackNode, duration: Double) -> TrackNode? {
        try? TrackNode(
            type: node.type,
            title: node.title,
            hash: node.hash,
            work: node.work,
            workTitle: node.workTitle,
            mediaStreamUrl: node.mediaStreamUrl,
            mediaDownloadUrl: node.mediaDownloadUrl,
            size: node.size,
            duration: duration,
            children: node.children,
            sourceTrackMount: node.sourceTrackMount,
            sourceModifiedAt: node.sourceModifiedAt,
            formatHint: node.formatHint
        )
    }

    /// 解析单个文件的直链，供播放、预览及按页懒探测时长复用。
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
        let activeBaseURL = await mirrorPool.currentBaseURL
        let url: URL
        if let raw = payload.rawURL?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty,
           let direct = URL(string: raw) {
            url = direct
        } else if let directFallback = Self.directProxyURL(baseURL: activeBaseURL, filePath: filePath, sign: payload.sign) {
            url = directFallback
        } else {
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
            headers: profile.mediaHeaders,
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

    private static func compareFilesNewestFirst(_ lhs: AListEntry, _ rhs: AListEntry) -> Bool {
        let lhsDate = AListDisplayName.leadingBracketDate(in: lhs.name)
        let rhsDate = AListDisplayName.leadingBracketDate(in: rhs.name)
        if let lhsDate, let rhsDate, lhsDate != rhsDate {
            return lhsDate > rhsDate
        }
        if (lhsDate != nil) != (rhsDate != nil) {
            return lhsDate != nil
        }
        let lhsMod = lhs.sourceModifiedAt
        let rhsMod = rhs.sourceModifiedAt
        if let lhsMod, let rhsMod, lhsMod != rhsMod {
            return lhsMod > rhsMod
        }
        if (lhsMod != nil) != (rhsMod != nil) {
            return lhsMod != nil
        }
        return lhs.name.localizedStandardCompare(rhs.name) == .orderedDescending
    }

    private enum MirrorAttemptOutcome<T> {
        case succeeded(T)
        case businessFailure(Error)
        case mirrorFailure(Error)
    }

    private func post<T: Decodable>(_ path: String, body: [String: Any]) async throws -> T {
        let data = try JSONSerialization.data(withJSONObject: body)
        let (epoch, candidates) = await mirrorPool.orderedCandidates()
        var lastError: Error?
        for (offset, candidateBaseURL) in candidates.enumerated() {
            try Task.checkCancellation()
            let hasRemainingMirrors = offset < candidates.count - 1
            let timeout = (candidates.count > 1 && hasRemainingMirrors) ? Self.mirrorFailoverTimeout : nil
            let outcome: MirrorAttemptOutcome<T> = try await performPostAttempt(
                path,
                body: body,
                bodyData: data,
                baseURL: candidateBaseURL,
                timeoutInterval: timeout
            )
            switch outcome {
            case .succeeded(let payload):
                await mirrorPool.markSucceeded(candidateBaseURL, epoch: epoch)
                return payload
            case .businessFailure(let error):
                await mirrorPool.markSucceeded(candidateBaseURL, epoch: epoch)
                throw error
            case .mirrorFailure(let error):
                lastError = error
                if hasRemainingMirrors {
                    let host = candidateBaseURL.host ?? candidateBaseURL.absoluteString
                    NeiroLogger(category: "ExternalSource").warning("AList 镜像请求失败，轮换下一镜像: \(host)")
                }
            }
        }
        throw lastError ?? ExternalSourceError.invalidResponse
    }

    private func performPostAttempt<T: Decodable>(
        _ path: String,
        body: [String: Any],
        bodyData: Data,
        baseURL: URL,
        timeoutInterval: TimeInterval?
    ) async throws -> MirrorAttemptOutcome<T> {
        let url = baseURL.appendingPathComponent(path)
        var request = try ExternalSourceRequestFactory.makePOST(url, body: bodyData, accept: "application/json")
        for (headerName, headerValue) in profile.requestHeaders {
            request.setValue(headerValue, forHTTPHeaderField: headerName)
        }
        if let timeoutInterval {
            request.timeoutInterval = timeoutInterval
        }
        let responseData: Data
        let response: URLResponse
        do {
            try Task.checkCancellation()
            (responseData, response) = try await AppNetworkSessions.shared.current(session).data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let urlError as URLError where urlError.code == .cancelled {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            return .mirrorFailure(error)
        }

        let status = ExternalHTTPValidator.statusCode(response)
        if status == 429 {
            return .businessFailure(ExternalSourceError.rateLimited(
                retryAfterSeconds: Self.retryAfterSeconds(from: response)
            ))
        }
        let contentType = ExternalHTTPValidator.header(response, name: "Content-Type")?.lowercased() ?? ""
        let isJSONStatusEnvelope = status.map { [400, 401, 403, 404, 422].contains($0) } == true
            && contentType.hasPrefix("application/json")
        do {
            if !isJSONStatusEnvelope {
                try ExternalHTTPValidator.validate(response, expectedContentTypePrefix: "application/json")
            }
            try ExternalHTTPValidator.validateBodySize(responseData)
        } catch {
            return .mirrorFailure(error)
        }

        let envelope: AListEnvelope<T>
        do {
            envelope = try JSONDecoder().decode(AListEnvelope<T>.self, from: responseData)
        } catch let error as DecodingError {
            return .mirrorFailure(Self.decodingFailure(error, endpoint: path))
        } catch {
            return .mirrorFailure(error)
        }

        if envelope.code == 429 {
            return .businessFailure(ExternalSourceError.rateLimited(
                retryAfterSeconds: Self.retryAfterSeconds(from: response)
            ))
        }

        if envelope.code == 401 || envelope.code == 403 {
            // 业务拒绝已经确定；只读取可选的结构化原因，不按英文错误文案猜会员等级。
            let object = try? JSONSerialization.jsonObject(with: responseData) as? [String: Any]
            let details = object?["data"] as? [String: Any]
            let requirement: ExternalSourceAccessRequirement = details?["reason"] as? String == "tier"
                ? .membership : .permission
            let pagePath = AListPaths.normalize(body["path"] as? String ?? "")
            return .businessFailure(ExternalSourceError.accessRestricted(
                requirement: requirement,
                sourcePageURL: baseURL.appendingPathComponent(pagePath)
            ))
        }
        guard envelope.code == 200 else {
            return .businessFailure(ExternalSourceError.remoteApplicationError(
                code: envelope.code,
                message: envelope.message ?? ""
            ))
        }
        if isJSONStatusEnvelope {
            do {
                try ExternalHTTPValidator.validate(response)
            } catch {
                return .businessFailure(error)
            }
        }
        guard let payload = envelope.data else {
            return .businessFailure(ExternalSourceError.malformedResponse(endpoint: path, field: "data"))
        }
        return .succeeded(payload)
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
    private func makeWork(rawWorkKey: String, baseURL: URL) throws -> Work {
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
                sourcePageURL: baseURL.appendingPathComponent(key),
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
            rating: rich.rateAverage2dp ?? rich.rateAverage ?? existing?.rating,
            ratingCount: rich.rateCount ?? existing?.ratingCount,
            salesCount: rich.dlCount ?? existing?.salesCount,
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
                coverURL: rich.normalizedCoverURL ?? $0.coverURL ?? ExternalDLsiteArtwork.coverURL(catalogRJ: rj),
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

    private func makeDirectoryWork(rawWorkKey: String, sourceModifiedAt: Date? = nil, baseURL: URL) throws -> Work {
        var work = try makeWork(rawWorkKey: rawWorkKey, baseURL: baseURL)
        work.isSourceDirectory = true
        work.externalMetadata = sourceModifiedAt.map { ExternalWorkMetadata(sourceModifiedAt: $0) }
        return work
    }

    private func coverURL(forRJ rj: String?) -> URL? {
        guard let baseURL = profile.coverBaseURL else { return nil }
        return ExternalDLsiteArtwork.coverURL(catalogRJ: rj, baseURL: baseURL)
    }

    /// 仅当 `raw_url` 缺失而响应携带有效 `sign` 时，回退构造 OpenList `/d/<path>?sign=...` 直链。
    private static func directProxyURL(baseURL: URL, filePath: String, sign: String?) -> URL? {
        guard let sign = sign?.trimmingCharacters(in: .whitespacesAndNewlines), !sign.isEmpty else {
            return nil
        }
        let segments = AListPaths.components(filePath)
        guard !segments.isEmpty else { return nil }
        var components = URLComponents()
        components.scheme = baseURL.scheme
        components.host = baseURL.host
        components.port = baseURL.port
        components.path = "/d/" + segments.joined(separator: "/")
        components.queryItems = [URLQueryItem(name: "sign", value: sign)]
        return components.url
    }

    private static func retryAfterSeconds(from response: URLResponse) -> Int? {
        guard let raw = ExternalHTTPValidator.header(response, name: "Retry-After")?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              let seconds = Int(raw), seconds > 0 else {
            return nil
        }
        return seconds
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

// MARK: - 镜像域名轮换池

/// 维护同一后端的候选镜像顺序；优先尝试最近连通成功的域名，失败时按序自动轮换。
/// `generation` 用于阻止慢速过期响应将已切换的可用镜像回退为故障域名。
private actor AListMirrorPool {
    private let candidates: [URL]
    private var activeIndex: Int = 0
    private var generation: UInt64 = 0

    init(candidates: [URL]) {
        self.candidates = candidates
    }

    var currentBaseURL: URL {
        candidates[activeIndex]
    }

    func orderedCandidates() -> (epoch: UInt64, urls: [URL]) {
        guard candidates.count > 1 else { return (generation, candidates) }
        let ordered = (0..<candidates.count).map { offset in
            candidates[(activeIndex + offset) % candidates.count]
        }
        return (generation, ordered)
    }

    func markSucceeded(_ url: URL, epoch: UInt64) {
        guard epoch == generation, let index = candidates.firstIndex(of: url) else { return }
        if index != activeIndex {
            activeIndex = index
            generation &+= 1
        }
    }
}

// MARK: - 时长缓存

/// 缓存单轨时长探测结果，容量满时按插入顺序淘汰，避免重复请求。
private actor AListDurationCache {
    private static let capacity = 2_048
    private var storage: [String: Double] = [:]
    private var order: [String] = []

    func duration(for key: String) -> Double? {
        storage[key]
    }

    func store(_ value: Double, for key: String) {
        if storage[key] == nil {
            order.append(key)
            if order.count > Self.capacity, let evicted = order.first {
                order.removeFirst()
                storage.removeValue(forKey: evicted)
            }
        }
        storage[key] = value
    }

    func invalidate() {
        storage.removeAll()
        order.removeAll()
    }
}
