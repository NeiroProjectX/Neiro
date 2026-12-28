import Foundation

/// 外源网页作品进度列表排序维度（贴合「我的进度」切换菜单）。
enum ExternalWebWorkSortOrder: String, CaseIterable, Identifiable {
    case markedAt
    case releaseDate
    case rating
    case title

    var id: String { rawValue }

    var label: String {
        switch self {
        case .markedAt:    return "标记时间"
        case .releaseDate: return "发布日期"
        case .rating:      return "作品评分"
        case .title:       return "标题名称"
        }
    }

    var defaultAscending: Bool { self == .title }
}

/// 目录文件树单曲进度列表排序维度（通用适用于外源与自建目录）。
enum FileTreeTrackSortOrder: String, CaseIterable, Identifiable {
    case markedAt
    case title
    case duration

    var id: String { rawValue }

    var label: String {
        switch self {
        case .markedAt: return "标记时间"
        case .title:    return "曲目名称"
        case .duration: return "曲目时长"
        }
    }

    var defaultAscending: Bool { self == .title }
}

/// 外源个人库与自建文件树个人库的隔离作用域。
enum ExternalLibraryScope: Equatable, Hashable, Sendable {
    case external
    case selfHosted(UUID)

    var scopeKey: String {
        switch self {
        case .external:
            return "external"
        case .selfHosted(let serverID):
            return AccountStorageScope.selfHostedAccountKey(serverID: serverID)
        }
    }
}

/// 保存在手机本机的一条外源网页作品记录（含收藏、标记进度、断点与失效标记）。
struct LocalExternalWebWorkRecord: Codable, Equatable, Hashable, Sendable, Identifiable {
    var id: String { identityKey }

    let identityKey: String
    let providerID: String
    let instanceID: String
    let rawWorkKey: String
    var sourceBadge: String
    var catalogRJ: String?
    var sourcePageURLString: String?
    var coverURLString: String?
    var title: String
    var circleName: String
    var voiceActors: [String]
    var genres: [String]
    var rating: Double?
    var durationSeconds: Int?
    var ageLabel: String?
    var releaseDate: String?
    var isAdultContent: Bool

    var progress: ReviewProgress?
    var isFavourite: Bool
    var markedAt: Date?
    var updatedAt: Date

    var lastPlayedAt: Date?
    var lastTrackKey: String?
    var lastTrackTitle: String?
    var lastPosition: Double?
    var lastDuration: Double?
    var isSourceRemoved: Bool

    enum CodingKeys: String, CodingKey {
        case identityKey, providerID, instanceID, rawWorkKey, sourceBadge
        case catalogRJ, sourcePageURLString, coverURLString, title, circleName
        case voiceActors, genres, rating, durationSeconds, ageLabel, releaseDate, isAdultContent
        case progress, isFavourite, markedAt, updatedAt
        case lastPlayedAt, lastTrackKey, lastTrackTitle, lastPosition, lastDuration, isSourceRemoved
    }

    init(
        identityKey: String,
        providerID: String,
        instanceID: String,
        rawWorkKey: String,
        sourceBadge: String,
        catalogRJ: String?,
        sourcePageURLString: String?,
        coverURLString: String?,
        title: String,
        circleName: String,
        voiceActors: [String],
        genres: [String],
        rating: Double?,
        durationSeconds: Int?,
        ageLabel: String?,
        releaseDate: String?,
        isAdultContent: Bool,
        progress: ReviewProgress?,
        isFavourite: Bool,
        markedAt: Date?,
        updatedAt: Date,
        lastPlayedAt: Date?,
        lastTrackKey: String?,
        lastTrackTitle: String?,
        lastPosition: Double?,
        lastDuration: Double?,
        isSourceRemoved: Bool
    ) {
        self.identityKey = identityKey
        self.providerID = providerID
        self.instanceID = instanceID
        self.rawWorkKey = rawWorkKey
        self.sourceBadge = sourceBadge
        self.catalogRJ = catalogRJ
        self.sourcePageURLString = sourcePageURLString
        self.coverURLString = coverURLString
        self.title = title
        self.circleName = circleName
        self.voiceActors = voiceActors
        self.genres = genres
        self.rating = rating
        self.durationSeconds = durationSeconds
        self.ageLabel = ageLabel
        self.releaseDate = releaseDate
        self.isAdultContent = isAdultContent
        self.progress = progress
        self.isFavourite = isFavourite
        self.markedAt = markedAt
        self.updatedAt = updatedAt
        self.lastPlayedAt = lastPlayedAt
        self.lastTrackKey = lastTrackKey
        self.lastTrackTitle = lastTrackTitle
        self.lastPosition = lastPosition
        self.lastDuration = lastDuration
        self.isSourceRemoved = isSourceRemoved
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        identityKey = try c.decode(String.self, forKey: .identityKey)
        providerID = try c.decode(String.self, forKey: .providerID)
        instanceID = (try? c.decodeIfPresent(String.self, forKey: .instanceID)) ?? ""
        rawWorkKey = (try? c.decodeIfPresent(String.self, forKey: .rawWorkKey)) ?? ""
        sourceBadge = (try? c.decodeIfPresent(String.self, forKey: .sourceBadge)) ?? providerID
        catalogRJ = try? c.decodeIfPresent(String.self, forKey: .catalogRJ)
        sourcePageURLString = try? c.decodeIfPresent(String.self, forKey: .sourcePageURLString)
        coverURLString = try? c.decodeIfPresent(String.self, forKey: .coverURLString)
        title = (try? c.decodeIfPresent(String.self, forKey: .title)) ?? ""
        circleName = (try? c.decodeIfPresent(String.self, forKey: .circleName)) ?? ""
        voiceActors = (try? c.decodeIfPresent([String].self, forKey: .voiceActors)) ?? []
        genres = (try? c.decodeIfPresent([String].self, forKey: .genres)) ?? []
        rating = try? c.decodeIfPresent(Double.self, forKey: .rating)
        durationSeconds = try? c.decodeIfPresent(Int.self, forKey: .durationSeconds)
        ageLabel = try? c.decodeIfPresent(String.self, forKey: .ageLabel)
        releaseDate = try? c.decodeIfPresent(String.self, forKey: .releaseDate)
        isAdultContent = (try? c.decodeIfPresent(Bool.self, forKey: .isAdultContent)) ?? false
        progress = try? c.decodeIfPresent(ReviewProgress.self, forKey: .progress)
        isFavourite = (try? c.decodeIfPresent(Bool.self, forKey: .isFavourite)) ?? false
        markedAt = try? c.decodeIfPresent(Date.self, forKey: .markedAt)
        updatedAt = (try? c.decodeIfPresent(Date.self, forKey: .updatedAt)) ?? Date()
        lastPlayedAt = try? c.decodeIfPresent(Date.self, forKey: .lastPlayedAt)
        lastTrackKey = try? c.decodeIfPresent(String.self, forKey: .lastTrackKey)
        lastTrackTitle = try? c.decodeIfPresent(String.self, forKey: .lastTrackTitle)
        lastPosition = try? c.decodeIfPresent(Double.self, forKey: .lastPosition)
        lastDuration = try? c.decodeIfPresent(Double.self, forKey: .lastDuration)
        isSourceRemoved = (try? c.decodeIfPresent(Bool.self, forKey: .isSourceRemoved)) ?? false
    }

    var twoLetterCode: String {
        ExternalSourceID.twoLetterCode(providerID: providerID, instanceID: instanceID)
    }

    var shouldPersist: Bool {
        isFavourite || progress != nil || lastPlayedAt != nil
    }

    /// 按稳定性哈希生成负值虚拟作品 ID，仅用于 SwiftUI 列表标识，不冲突主站正整数与本地导入 ID。
    static func virtualWorkID(for identityKey: String) -> Int {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in identityKey.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        let magnitude = Int((hash & 0x3FFF_FFFF) + 1_000_000_000)
        return -magnitude
    }

    /// 将本地快照明细组装为可复用于主站卡片、详情与长按菜单的 `Work`。
    func toWork() -> Work {
        let mount = SourceMountIdentity(
            providerID: providerID,
            instanceID: instanceID,
            rawWorkKey: rawWorkKey,
            catalogRJ: catalogRJ,
            sourcePageURL: sourcePageURLString.flatMap(URL.init(string:)),
            coverURL: coverURLString.flatMap(URL.init(string:)),
            displayTitle: title,
            sourceBadge: sourceBadge
        )
        let metadata = ExternalWorkMetadata(
            rating: rating,
            releaseDate: releaseDate,
            genres: genres,
            circleName: circleName.isEmpty ? nil : circleName,
            voiceActors: voiceActors,
            ageRating: ageLabel,
            totalDurationSeconds: durationSeconds,
            hasCatalogEnrichment: !(circleName.isEmpty && voiceActors.isEmpty && genres.isEmpty && coverURLString == nil)
        )
        let fallback = (try? Work(
            id: Self.virtualWorkID(for: identityKey),
            title: title,
            sourceId: catalogRJ,
            sourceUrl: sourcePageURLString,
            circleName: circleName.isEmpty ? nil : circleName,
            progress: progress?.rawValue,
            sourceMount: mount
        ))
        var resolved = fallback ?? Work.seedPlaceholder(
            id: Self.virtualWorkID(for: identityKey),
            title: title,
            sourceId: catalogRJ
        )
        resolved.externalMetadata = metadata
        return resolved
    }
}

/// 保存在手机本机的一首文件树曲目记录（适配 OpenList/AList 外源与自建无编目文件树）。
struct LocalFileTreeTrackRecord: Codable, Equatable, Hashable, Sendable, Identifiable {
    var id: String { trackIdentityKey }

    let trackIdentityKey: String
    let scopeKey: String
    let providerID: String
    let instanceID: String
    let twoLetterCode: String
    var directoryPath: String
    var rawWorkKey: String
    var rawTrackKey: String
    var trackTitle: String
    var fileExt: String
    var fileSize: Int?
    var durationSeconds: Double?

    var progress: ReviewProgress?
    var isFavourite: Bool
    var markedAt: Date?
    var updatedAt: Date

    var lastPlayedAt: Date?
    var lastPosition: Double?
    var lastDuration: Double?
    var hasCompletedPlayback: Bool
    var isSourceRemoved: Bool

    /// 自建服务器纯文件树条目可附带原服务端作品主键与流地址，便于从收藏/歌单直接播放与回跳。
    var selfHostedWorkID: Int?
    var selfHostedTrackHash: String?
    var mediaStreamUrl: String? = nil
    var artworkURLString: String? = nil

    enum CodingKeys: String, CodingKey {
        case trackIdentityKey, scopeKey, providerID, instanceID, twoLetterCode
        case directoryPath, rawWorkKey, rawTrackKey, trackTitle, fileExt, fileSize, durationSeconds
        case progress, isFavourite, markedAt, updatedAt
        case lastPlayedAt, lastPosition, lastDuration, hasCompletedPlayback, isSourceRemoved
        case selfHostedWorkID, selfHostedTrackHash, mediaStreamUrl, artworkURLString
    }

    init(
        trackIdentityKey: String,
        scopeKey: String,
        providerID: String,
        instanceID: String,
        twoLetterCode: String,
        directoryPath: String,
        rawWorkKey: String,
        rawTrackKey: String,
        trackTitle: String,
        fileExt: String,
        fileSize: Int?,
        durationSeconds: Double?,
        progress: ReviewProgress?,
        isFavourite: Bool,
        markedAt: Date?,
        updatedAt: Date,
        lastPlayedAt: Date?,
        lastPosition: Double?,
        lastDuration: Double?,
        hasCompletedPlayback: Bool = false,
        isSourceRemoved: Bool,
        selfHostedWorkID: Int?,
        selfHostedTrackHash: String?,
        mediaStreamUrl: String? = nil,
        artworkURLString: String? = nil
    ) {
        self.trackIdentityKey = trackIdentityKey
        self.scopeKey = scopeKey
        self.providerID = providerID
        self.instanceID = instanceID
        self.twoLetterCode = twoLetterCode
        self.directoryPath = directoryPath
        self.rawWorkKey = rawWorkKey
        self.rawTrackKey = rawTrackKey
        self.trackTitle = trackTitle
        self.fileExt = fileExt
        self.fileSize = fileSize
        self.durationSeconds = durationSeconds
        self.progress = progress
        self.isFavourite = isFavourite
        self.markedAt = markedAt
        self.updatedAt = updatedAt
        self.lastPlayedAt = lastPlayedAt
        self.lastPosition = lastPosition
        self.lastDuration = lastDuration
        self.hasCompletedPlayback = hasCompletedPlayback
        self.isSourceRemoved = isSourceRemoved
        self.selfHostedWorkID = selfHostedWorkID
        self.selfHostedTrackHash = selfHostedTrackHash
        self.mediaStreamUrl = mediaStreamUrl
        self.artworkURLString = artworkURLString
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        trackIdentityKey = try c.decode(String.self, forKey: .trackIdentityKey)
        scopeKey = (try? c.decodeIfPresent(String.self, forKey: .scopeKey)) ?? "external"
        providerID = try c.decode(String.self, forKey: .providerID)
        instanceID = (try? c.decodeIfPresent(String.self, forKey: .instanceID)) ?? ""
        twoLetterCode = (try? c.decodeIfPresent(String.self, forKey: .twoLetterCode)) ?? ExternalSourceID.twoLetterCode(providerID: providerID, instanceID: instanceID)
        directoryPath = (try? c.decodeIfPresent(String.self, forKey: .directoryPath)) ?? ""
        rawWorkKey = (try? c.decodeIfPresent(String.self, forKey: .rawWorkKey)) ?? ""
        rawTrackKey = (try? c.decodeIfPresent(String.self, forKey: .rawTrackKey)) ?? ""
        trackTitle = (try? c.decodeIfPresent(String.self, forKey: .trackTitle)) ?? ""
        fileExt = (try? c.decodeIfPresent(String.self, forKey: .fileExt)) ?? ""
        fileSize = try? c.decodeIfPresent(Int.self, forKey: .fileSize)
        durationSeconds = try? c.decodeIfPresent(Double.self, forKey: .durationSeconds)
        progress = try? c.decodeIfPresent(ReviewProgress.self, forKey: .progress)
        isFavourite = (try? c.decodeIfPresent(Bool.self, forKey: .isFavourite)) ?? false
        markedAt = try? c.decodeIfPresent(Date.self, forKey: .markedAt)
        updatedAt = (try? c.decodeIfPresent(Date.self, forKey: .updatedAt)) ?? Date()
        lastPlayedAt = try? c.decodeIfPresent(Date.self, forKey: .lastPlayedAt)
        lastPosition = try? c.decodeIfPresent(Double.self, forKey: .lastPosition)
        lastDuration = try? c.decodeIfPresent(Double.self, forKey: .lastDuration)
        hasCompletedPlayback = (try? c.decodeIfPresent(Bool.self, forKey: .hasCompletedPlayback)) ?? false
        isSourceRemoved = (try? c.decodeIfPresent(Bool.self, forKey: .isSourceRemoved)) ?? false
        selfHostedWorkID = try? c.decodeIfPresent(Int.self, forKey: .selfHostedWorkID)
        selfHostedTrackHash = try? c.decodeIfPresent(String.self, forKey: .selfHostedTrackHash)
        mediaStreamUrl = Self.strippedSignedStreamURL(try? c.decodeIfPresent(String.self, forKey: .mediaStreamUrl))
        artworkURLString = try? c.decodeIfPresent(String.self, forKey: .artworkURLString)
    }

    /// 过滤带瞬时签名的媒体链接（如 `sign=` / `token=` / `expires=`），避免过期直链写入长期账本导致日后失效。
    static func strippedSignedStreamURL(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty,
              let url = URL(string: trimmed) else { return nil }
        if let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let items = components.queryItems {
            let transientParams: Set<String> = ["sign", "token", "expires", "signature", "auth_key"]
            if items.contains(where: { transientParams.contains($0.name.lowercased()) }) {
                return nil
            }
        }
        return trimmed
    }

    var shouldPersist: Bool {
        isFavourite || progress != nil || lastPlayedAt != nil || hasCompletedPlayback
    }

    /// 供界面次级行展示的文件大小与时长文本，与主站 `FileBrowserView` 口径一致。
    var formattedMetaLine: String {
        var parts: [String] = []
        let upperExt = fileExt.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if !upperExt.isEmpty { parts.append(upperExt) }
        if let fileSize, fileSize > 0 {
            parts.append(ByteCountFormatter.string(fromByteCount: Int64(fileSize), countStyle: .file))
        }
        if let dur = durationSeconds ?? lastDuration, dur > 0 {
            let total = Int(dur.rounded(.towardZero))
            let m = total / 60
            let s = total % 60
            parts.append(String(format: "%d:%02d", m, s))
        }
        return parts.joined(separator: " · ")
    }

    /// 当单曲收听超过 2 分钟（120 秒）或已听完时生成纯文字状态标签，按总分钟累计（超 1 小时亦显示 `已听 80 分`）。
    static func formattedListenedStatusLabel(position: Double?, completed: Bool) -> (text: String, isCompleted: Bool)? {
        if completed {
            return (NeiroLocalization.string("已听完"), true)
        }
        guard let position, position.isFinite, position >= 120 else { return nil }
        let totalMinutes = Int((position / 60.0).rounded(.towardZero))
        guard totalMinutes >= 2 else { return nil }
        return (String(format: NeiroLocalization.string("已听 %lld 分"), Int64(totalMinutes)), false)
    }

    /// 若存在有效未完播断点（>= 5 秒），返回可直接用于续播的秒数位置。
    static func validResumePosition(position: Double?, duration: Double?, completed: Bool) -> Double? {
        guard !completed, let position, position.isFinite, position >= 5 else { return nil }
        if let duration, duration.isFinite, duration > 0, duration - position < 10 {
            return nil
        }
        return position
    }

    var formattedListenedStatusLabel: (text: String, isCompleted: Bool)? {
        Self.formattedListenedStatusLabel(position: lastPosition, completed: hasCompletedPlayback)
    }

    var validResumePosition: Double? {
        Self.validResumePosition(
            position: lastPosition,
            duration: lastDuration ?? durationSeconds,
            completed: hasCompletedPlayback
        )
    }
}

/// 本地播放列表中的单条成员引用（支持网页作品、文件树单曲与自建编目作品）。
struct LocalPersonalPlaylistEntry: Codable, Equatable, Hashable, Sendable, Identifiable {
    enum Kind: Codable, Equatable, Hashable, Sendable {
        case webWork(identityKey: String)
        case fileTreeTrack(identityKey: String)
        case catalogWork(workID: Int, sourceID: String?, title: String?)
    }

    var id: String { stableKey }
    let kind: Kind
    var addedAt: Date

    var stableKey: String {
        switch kind {
        case .webWork(let key):
            return "web|\(key)"
        case .fileTreeTrack(let key):
            return "tree|\(key)"
        case .catalogWork(let workID, _, _):
            return "cat|\(workID)"
        }
    }
}

/// 本地自建播放列表（外源统一歌单或自建文件树单首歌单）。
struct LocalPersonalPlaylist: Codable, Equatable, Hashable, Sendable, Identifiable {
    let id: UUID
    let scopeKey: String
    var title: String
    var description: String? = nil
    let createdAt: Date
    var updatedAt: Date
    var entries: [LocalPersonalPlaylistEntry]

    enum CodingKeys: String, CodingKey {
        case id, scopeKey, title, description, createdAt, updatedAt, entries
    }

    init(
        id: UUID,
        scopeKey: String,
        title: String,
        description: String? = nil,
        createdAt: Date,
        updatedAt: Date,
        entries: [LocalPersonalPlaylistEntry]
    ) {
        self.id = id
        self.scopeKey = scopeKey
        self.title = title
        self.description = description
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.entries = entries
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
        scopeKey = (try? c.decodeIfPresent(String.self, forKey: .scopeKey)) ?? "external"
        title = (try? c.decodeIfPresent(String.self, forKey: .title)) ?? ""
        description = try? c.decodeIfPresent(String.self, forKey: .description)
        createdAt = (try? c.decodeIfPresent(Date.self, forKey: .createdAt)) ?? Date()
        updatedAt = (try? c.decodeIfPresent(Date.self, forKey: .updatedAt)) ?? createdAt
        entries = c.decodeLossyArray([LocalPersonalPlaylistEntry].self, forKey: .entries)
    }
}

/// 外源收听统计时间线单次收听明细（支持网页作品与文件树单轨，与统计日统计同步落盘）。
struct ExternalListeningSessionRecord: Codable, Equatable, Hashable, Sendable, Identifiable {
    let id: String
    let statisticalDay: String
    let itemKey: String
    let twoLetterCode: String
    let providerID: String
    let instanceID: String
    let rawWorkKey: String
    let workID: Int
    var workTitle: String
    var circleName: String
    var catalogRJ: String?
    var coverURLString: String?
    var trackKey: String
    var trackTitle: String
    let startedAt: Date
    var endedAt: Date
    var durationSeconds: Double
    var countsAsTrackPlay: Bool = true
    var hourBuckets: [Int: Double] = [:]

    enum CodingKeys: String, CodingKey {
        case id, statisticalDay, itemKey, twoLetterCode, providerID, instanceID
        case rawWorkKey, workID, workTitle, circleName, catalogRJ, coverURLString
        case trackKey, trackTitle, startedAt, endedAt, durationSeconds
        case countsAsTrackPlay, hourBuckets
    }

    init(
        id: String,
        statisticalDay: String,
        itemKey: String,
        twoLetterCode: String,
        providerID: String,
        instanceID: String,
        rawWorkKey: String,
        workID: Int,
        workTitle: String,
        circleName: String,
        catalogRJ: String?,
        coverURLString: String?,
        trackKey: String,
        trackTitle: String,
        startedAt: Date,
        endedAt: Date,
        durationSeconds: Double,
        countsAsTrackPlay: Bool = true,
        hourBuckets: [Int: Double] = [:]
    ) {
        self.id = id
        self.statisticalDay = statisticalDay
        self.itemKey = itemKey
        self.twoLetterCode = twoLetterCode
        self.providerID = providerID
        self.instanceID = instanceID
        self.rawWorkKey = rawWorkKey
        self.workID = workID
        self.workTitle = workTitle
        self.circleName = circleName
        self.catalogRJ = catalogRJ
        self.coverURLString = coverURLString
        self.trackKey = trackKey
        self.trackTitle = trackTitle
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.durationSeconds = durationSeconds
        self.countsAsTrackPlay = countsAsTrackPlay
        self.hourBuckets = hourBuckets
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        statisticalDay = try c.decode(String.self, forKey: .statisticalDay)
        itemKey = try c.decode(String.self, forKey: .itemKey)
        providerID = (try? c.decodeIfPresent(String.self, forKey: .providerID)) ?? ExternalSourceID.alistProvider
        instanceID = (try? c.decodeIfPresent(String.self, forKey: .instanceID)) ?? ""
        twoLetterCode = (try? c.decodeIfPresent(String.self, forKey: .twoLetterCode)) ?? ExternalSourceID.twoLetterCode(providerID: providerID, instanceID: instanceID)
        rawWorkKey = (try? c.decodeIfPresent(String.self, forKey: .rawWorkKey)) ?? ""
        workID = (try? c.decodeIfPresent(Int.self, forKey: .workID)) ?? LocalExternalWebWorkRecord.virtualWorkID(for: itemKey)
        workTitle = (try? c.decodeIfPresent(String.self, forKey: .workTitle)) ?? ""
        circleName = (try? c.decodeIfPresent(String.self, forKey: .circleName)) ?? ""
        catalogRJ = try? c.decodeIfPresent(String.self, forKey: .catalogRJ)
        coverURLString = try? c.decodeIfPresent(String.self, forKey: .coverURLString)
        trackKey = (try? c.decodeIfPresent(String.self, forKey: .trackKey)) ?? ""
        trackTitle = (try? c.decodeIfPresent(String.self, forKey: .trackTitle)) ?? ""
        startedAt = try c.decode(Date.self, forKey: .startedAt)
        endedAt = (try? c.decodeIfPresent(Date.self, forKey: .endedAt)) ?? startedAt
        durationSeconds = (try? c.decodeIfPresent(Double.self, forKey: .durationSeconds)) ?? 0
        countsAsTrackPlay = (try? c.decodeIfPresent(Bool.self, forKey: .countsAsTrackPlay)) ?? true
        hourBuckets = (try? c.decodeIfPresent([Int: Double].self, forKey: .hourBuckets)) ?? [:]
    }
}

/// 按统计日保存的外源收听汇总（不含癖好雷达标签与声优计数）。
struct ExternalListeningDayStat: Codable, Equatable, Sendable {
    /// 格式 `yyyy-MM-dd`（按统计触发时的本地日历日）。
    let dayKey: String
    var totalSeconds: Double
    var trackPlays: Int
    var secondsBySiteCode: [String: Double]
    var hourlySeconds: [Int: Double]
    var touchedItemKeys: Set<String>

    enum CodingKeys: String, CodingKey {
        case dayKey, totalSeconds, trackPlays, secondsBySiteCode, hourlySeconds, touchedItemKeys
    }

    init(
        dayKey: String,
        totalSeconds: Double,
        trackPlays: Int,
        secondsBySiteCode: [String: Double],
        hourlySeconds: [Int: Double],
        touchedItemKeys: Set<String>
    ) {
        self.dayKey = dayKey
        self.totalSeconds = totalSeconds
        self.trackPlays = trackPlays
        self.secondsBySiteCode = secondsBySiteCode
        self.hourlySeconds = hourlySeconds
        self.touchedItemKeys = touchedItemKeys
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        dayKey = try c.decode(String.self, forKey: .dayKey)
        totalSeconds = (try? c.decodeIfPresent(Double.self, forKey: .totalSeconds)) ?? 0
        trackPlays = (try? c.decodeIfPresent(Int.self, forKey: .trackPlays)) ?? 0
        secondsBySiteCode = (try? c.decodeIfPresent([String: Double].self, forKey: .secondsBySiteCode)) ?? [:]
        hourlySeconds = (try? c.decodeIfPresent([Int: Double].self, forKey: .hourlySeconds)) ?? [:]
        touchedItemKeys = (try? c.decodeIfPresent(Set<String>.self, forKey: .touchedItemKeys)) ?? []
    }

    func merged(with other: ExternalListeningDayStat) -> ExternalListeningDayStat {
        var copy = self
        copy.totalSeconds = max(totalSeconds, other.totalSeconds)
        copy.trackPlays = max(trackPlays, other.trackPlays)
        copy.touchedItemKeys.formUnion(other.touchedItemKeys)
        for (code, value) in other.secondsBySiteCode {
            copy.secondsBySiteCode[code] = max(copy.secondsBySiteCode[code] ?? 0, value)
        }
        for (hour, value) in other.hourlySeconds {
            copy.hourlySeconds[hour] = max(copy.hourlySeconds[hour] ?? 0, value)
        }
        return copy
    }
}

/// 逐条容错解码容器，防止单条记录结构变化导致整份外源或自建账本数组整体丢失。
private struct LossyDecodableElement<Element: Decodable>: Decodable {
    let element: Element?

    init(from decoder: Decoder) {
        element = try? Element(from: decoder)
    }
}

private extension KeyedDecodingContainer {
    func decodeLossyArrayReportingCorruption<Element: Decodable>(
        _ type: [Element].Type,
        forKey key: Key
    ) -> (items: [Element], hadCorruption: Bool) {
        guard contains(key) else { return ([], false) }
        if let exact = try? decode(type, forKey: key) {
            return (exact, false)
        }
        guard let wrapped = try? decode([LossyDecodableElement<Element>].self, forKey: key) else {
            return ([], true)
        }
        return (wrapped.compactMap { elem in elem.element }, true)
    }

    func decodeLossyArray<Element: Decodable>(_ type: [Element].Type, forKey key: Key) -> [Element] {
        decodeLossyArrayReportingCorruption(type, forKey: key).items
    }
}

private struct CheckedExternalPersonalLibrarySnapshotDecoder: Decodable {
    let snapshot: ExternalPersonalLibrarySnapshot
    let hadLossyRecovery: Bool

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: ExternalPersonalLibrarySnapshot.CodingKeys.self)
        let version = (try? c.decodeIfPresent(Int.self, forKey: .version)) ?? 1
        let web = c.decodeLossyArrayReportingCorruption([LocalExternalWebWorkRecord].self, forKey: .webWorks)
        let tracks = c.decodeLossyArrayReportingCorruption([LocalFileTreeTrackRecord].self, forKey: .fileTreeTracks)
        let pls = c.decodeLossyArrayReportingCorruption([LocalPersonalPlaylist].self, forKey: .playlists)
        let stats = c.decodeLossyArrayReportingCorruption([ExternalListeningDayStat].self, forKey: .dailyStats)
        let sessions = c.decodeLossyArrayReportingCorruption([ExternalListeningSessionRecord].self, forKey: .dailySessions)
        self.snapshot = ExternalPersonalLibrarySnapshot(
            version: version,
            webWorks: web.items,
            fileTreeTracks: tracks.items,
            playlists: pls.items,
            dailyStats: stats.items,
            dailySessions: sessions.items
        )
        self.hadLossyRecovery = web.hadCorruption
            || tracks.hadCorruption
            || pls.hadCorruption
            || stats.hadCorruption
            || sessions.hadCorruption
    }
}

private struct CheckedSelfHostedFileTreeSnapshotDecoder: Decodable {
    let snapshot: SelfHostedFileTreeSnapshot
    let hadLossyRecovery: Bool

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: SelfHostedFileTreeSnapshot.CodingKeys.self)
        let version = (try? c.decodeIfPresent(Int.self, forKey: .version)) ?? 1
        let tracks = c.decodeLossyArrayReportingCorruption([LocalFileTreeTrackRecord].self, forKey: .fileTreeTracks)
        let pls = c.decodeLossyArrayReportingCorruption([LocalPersonalPlaylist].self, forKey: .playlists)
        self.snapshot = SelfHostedFileTreeSnapshot(
            version: version,
            fileTreeTracks: tracks.items,
            playlists: pls.items
        )
        self.hadLossyRecovery = tracks.hadCorruption || pls.hadCorruption
    }
}

/// 外源个人库完整本地快照，同时用于独立落盘与 `.neiro` 全量备份迁移。
struct ExternalPersonalLibrarySnapshot: Codable, Equatable, Sendable {
    static let currentVersion = 2

    var version: Int = currentVersion
    var webWorks: [LocalExternalWebWorkRecord] = []
    var fileTreeTracks: [LocalFileTreeTrackRecord] = []
    var playlists: [LocalPersonalPlaylist] = []
    var dailyStats: [ExternalListeningDayStat] = []
    var dailySessions: [ExternalListeningSessionRecord] = []

    enum CodingKeys: String, CodingKey {
        case version, webWorks, fileTreeTracks, playlists, dailyStats, dailySessions
    }

    init(
        version: Int = currentVersion,
        webWorks: [LocalExternalWebWorkRecord] = [],
        fileTreeTracks: [LocalFileTreeTrackRecord] = [],
        playlists: [LocalPersonalPlaylist] = [],
        dailyStats: [ExternalListeningDayStat] = [],
        dailySessions: [ExternalListeningSessionRecord] = []
    ) {
        self.version = version
        self.webWorks = webWorks
        self.fileTreeTracks = fileTreeTracks
        self.playlists = playlists
        self.dailyStats = dailyStats
        self.dailySessions = dailySessions
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = (try? c.decodeIfPresent(Int.self, forKey: .version)) ?? 1
        webWorks = c.decodeLossyArray([LocalExternalWebWorkRecord].self, forKey: .webWorks)
        fileTreeTracks = c.decodeLossyArray([LocalFileTreeTrackRecord].self, forKey: .fileTreeTracks)
        playlists = c.decodeLossyArray([LocalPersonalPlaylist].self, forKey: .playlists)
        dailyStats = c.decodeLossyArray([ExternalListeningDayStat].self, forKey: .dailyStats)
        dailySessions = c.decodeLossyArray([ExternalListeningSessionRecord].self, forKey: .dailySessions)
    }

    var isEmpty: Bool {
        webWorks.isEmpty && fileTreeTracks.isEmpty && playlists.isEmpty && dailyStats.isEmpty && dailySessions.isEmpty
    }

    static func decodeCheckingRecovery(
        from data: Data,
        using decoder: JSONDecoder
    ) throws -> (snapshot: ExternalPersonalLibrarySnapshot, hadLossyRecovery: Bool) {
        let checked = try decoder.decode(CheckedExternalPersonalLibrarySnapshotDecoder.self, from: data)
        return (checked.snapshot, checked.hadLossyRecovery)
    }
}

/// 单台自建服务器下的纯文件树单首个人记录与歌单快照，随自建作用域隔离存放与备份。
struct SelfHostedFileTreeSnapshot: Codable, Equatable, Sendable {
    static let currentVersion = 1

    var version: Int = currentVersion
    var fileTreeTracks: [LocalFileTreeTrackRecord] = []
    var playlists: [LocalPersonalPlaylist] = []

    enum CodingKeys: String, CodingKey {
        case version, fileTreeTracks, playlists
    }

    init(
        version: Int = currentVersion,
        fileTreeTracks: [LocalFileTreeTrackRecord] = [],
        playlists: [LocalPersonalPlaylist] = []
    ) {
        self.version = version
        self.fileTreeTracks = fileTreeTracks
        self.playlists = playlists
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = (try? c.decodeIfPresent(Int.self, forKey: .version)) ?? 1
        fileTreeTracks = c.decodeLossyArray([LocalFileTreeTrackRecord].self, forKey: .fileTreeTracks)
        playlists = c.decodeLossyArray([LocalPersonalPlaylist].self, forKey: .playlists)
    }

    var isEmpty: Bool {
        fileTreeTracks.isEmpty && playlists.isEmpty
    }

    static func decodeCheckingRecovery(
        from data: Data,
        using decoder: JSONDecoder
    ) throws -> (snapshot: SelfHostedFileTreeSnapshot, hadLossyRecovery: Bool) {
        let checked = try decoder.decode(CheckedSelfHostedFileTreeSnapshotDecoder.self, from: data)
        return (checked.snapshot, checked.hadLossyRecovery)
    }
}
