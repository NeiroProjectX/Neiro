import Foundation

/// 自建服务器 `/api/directories` 分页目录响应；仅在服务端主动声明支持目录能力时启用。
struct SelfHostedDirectoryResponse: Codable, Equatable, Sendable {
    let path: String
    let label: String?
    let items: [SelfHostedDirectoryEntry]
    let pagination: Pagination

    enum CodingKeys: String, CodingKey {
        case path, label, items, pagination
    }

    init(path: String = "",
         label: String? = nil,
         items: [SelfHostedDirectoryEntry],
         pagination: Pagination) {
        self.path = path
        self.label = label
        self.items = items
        self.pagination = pagination
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        path = (try? c.decodeIfPresent(String.self, forKey: .path)) ?? ""
        label = try? c.decodeIfPresent(String.self, forKey: .label)
        items = (try? c.decodeIfPresent([SelfHostedDirectoryEntry].self, forKey: .items)) ?? []
        pagination = (try? c.decodeIfPresent(Pagination.self, forKey: .pagination))
            ?? Pagination(currentPage: 1, pageSize: max(1, items.count), totalCount: items.count)
    }
}

/// 自建目录条目：文件夹（如声优分类）或平铺的音视频文件。
struct SelfHostedDirectoryEntry: Codable, Identifiable, Equatable, Hashable, Sendable {
    var id: String {
        if let hash, !hash.isEmpty { return "\(type.rawValue):\(hash)" }
        return "\(type.rawValue):\(path):\(name)"
    }

    let type: TrackNode.NodeType
    let name: String
    let path: String
    let hash: String?
    let workId: Int?
    let size: Int?
    let duration: Double?
    let formatHint: String?
    let mediaStreamUrl: String?
    let mediaDownloadUrl: String?
    let artworkUrl: String?
    let circleName: String?
    let voiceActors: [String]?
    let itemCount: Int?
    let modifiedAt: Date?

    var isFolder: Bool { type == .folder }

    enum CodingKeys: String, CodingKey {
        case type, name, title, path, hash, workId, size, duration, formatHint
        case mediaStreamUrl, mediaDownloadUrl, artworkUrl, circleName, voiceActors, itemCount, modifiedAt
    }

    init(type: TrackNode.NodeType,
         name: String,
         path: String,
         hash: String? = nil,
         workId: Int? = nil,
         size: Int? = nil,
         duration: Double? = nil,
         formatHint: String? = nil,
         mediaStreamUrl: String? = nil,
         mediaDownloadUrl: String? = nil,
         artworkUrl: String? = nil,
         circleName: String? = nil,
         voiceActors: [String]? = nil,
         itemCount: Int? = nil,
         modifiedAt: Date? = nil) {
        self.type = type
        self.name = name
        self.path = path
        self.hash = hash
        self.workId = workId
        self.size = size
        self.duration = duration
        self.formatHint = formatHint
        self.mediaStreamUrl = mediaStreamUrl
        self.mediaDownloadUrl = mediaDownloadUrl
        self.artworkUrl = artworkUrl
        self.circleName = circleName
        self.voiceActors = voiceActors
        self.itemCount = itemCount
        self.modifiedAt = modifiedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        type = (try? c.decodeIfPresent(TrackNode.NodeType.self, forKey: .type)) ?? .other
        let rawName = (try? c.decodeIfPresent(String.self, forKey: .name))
            ?? (try? c.decodeIfPresent(String.self, forKey: .title))
            ?? ""
        name = rawName
        path = (try? c.decodeIfPresent(String.self, forKey: .path)) ?? rawName
        hash = try? c.decodeIfPresent(String.self, forKey: .hash)
        workId = try? c.decodeIfPresent(Int.self, forKey: .workId)
        size = try? c.decodeIfPresent(Int.self, forKey: .size)
        duration = try? c.decodeIfPresent(Double.self, forKey: .duration)
        formatHint = try? c.decodeIfPresent(String.self, forKey: .formatHint)
        mediaStreamUrl = try? c.decodeIfPresent(String.self, forKey: .mediaStreamUrl)
        mediaDownloadUrl = try? c.decodeIfPresent(String.self, forKey: .mediaDownloadUrl)
        artworkUrl = try? c.decodeIfPresent(String.self, forKey: .artworkUrl)
        circleName = try? c.decodeIfPresent(String.self, forKey: .circleName)
        voiceActors = try? c.decodeIfPresent([String].self, forKey: .voiceActors)
        itemCount = try? c.decodeIfPresent(Int.self, forKey: .itemCount)
        if let rawDate = try? c.decodeIfPresent(String.self, forKey: .modifiedAt) {
            modifiedAt = Self.parseISO8601(rawDate)
        } else {
            modifiedAt = nil
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(type, forKey: .type)
        try c.encode(name, forKey: .name)
        try c.encode(path, forKey: .path)
        try c.encodeIfPresent(hash, forKey: .hash)
        try c.encodeIfPresent(workId, forKey: .workId)
        try c.encodeIfPresent(size, forKey: .size)
        try c.encodeIfPresent(duration, forKey: .duration)
        try c.encodeIfPresent(formatHint, forKey: .formatHint)
        try c.encodeIfPresent(mediaStreamUrl, forKey: .mediaStreamUrl)
        try c.encodeIfPresent(mediaDownloadUrl, forKey: .mediaDownloadUrl)
        try c.encodeIfPresent(artworkUrl, forKey: .artworkUrl)
        try c.encodeIfPresent(circleName, forKey: .circleName)
        try c.encodeIfPresent(voiceActors, forKey: .voiceActors)
        try c.encodeIfPresent(itemCount, forKey: .itemCount)
        if let modifiedAt {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            try c.encode(formatter.string(from: modifiedAt), forKey: .modifiedAt)
        }
    }

    /// 转换为共享 `TrackNode`，复用播放器、格式图标与文件预览逻辑。
    func asTrackNode() -> TrackNode? {
        let fallbackStream: String?
        if let mediaStreamUrl, !mediaStreamUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            fallbackStream = mediaStreamUrl
        } else if !isFolder, let hash, !hash.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            fallbackStream = "/api/media/stream/\(hash)"
        } else {
            fallbackStream = nil
        }
        return try? TrackNode(
            type: type,
            title: name,
            hash: hash ?? path,
            workTitle: circleName,
            mediaStreamUrl: fallbackStream,
            mediaDownloadUrl: mediaDownloadUrl,
            size: size,
            duration: duration,
            children: isFolder ? [] : nil,
            sourceModifiedAt: modifiedAt,
            formatHint: formatHint
        )
    }

    /// 构造自建目录直播音轨：按服务器下发或默认封面地址解析，缺失时由播放器自然回退；支持可播视频「只听音频」模式。
    func toAudioTrack(baseURL: URL,
                      mediaRoute: AudioMediaRoute,
                      directoryFolderName: String?,
                      directoryKey: String? = nil,
                      allowsPlayableVideo: Bool = false,
                      selfHostedServerID: UUID? = nil) -> AudioTrack? {
        guard let node = asTrackNode(), node.isAudio || (allowsPlayableVideo && node.isNativelyPlayableVideoFile) else {
            return nil
        }
        let resolvedArtwork: String?
        if let rawArt = artworkUrl?.trimmingCharacters(in: .whitespacesAndNewlines), !rawArt.isEmpty,
           let artURL = SelfHostedServerStore.resolveURLString(rawArt, against: baseURL) {
            resolvedArtwork = artURL.absoluteString
        } else {
            resolvedArtwork = nil
        }
        let trimmedCircle = circleName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedFolder = directoryFolderName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedCircle = !trimmedCircle.isEmpty ? trimmedCircle : (!trimmedFolder.isEmpty ? trimmedFolder : nil)
        let normalizedActors = AudioTrack.normalizedVoiceActorNames(voiceActors)
        let resolvedActors = normalizedActors.isEmpty ? nil : normalizedActors
        return AudioTrack(
            from: node,
            workId: workId,
            baseURL: baseURL,
            artworkUrl: resolvedArtwork,
            sourceId: nil,
            workTitle: resolvedCircle,
            circleName: resolvedCircle,
            voiceActors: resolvedActors,
            mediaRoute: mediaRoute,
            allowsPlayableVideo: allowsPlayableVideo,
            isFromDirectoryTree: true,
            selfHostedDirectoryKey: directoryKey ?? (workId.flatMap { $0 > 0 ? String($0) : nil } ?? "root"),
            selfHostedServerID: selfHostedServerID
        )
    }

    private static func parseISO8601(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: trimmed) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: trimmed)
    }
}
