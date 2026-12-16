import Foundation
import CryptoKit

// MARK: - 本地音频来源定义与格式边界

enum LocalAudioSource {
    static let sourceType = "local_import"
    static let homeVisibilityStorageKey = "showLocalAudioEntryOnHome"
    static let libraryFolderName = "NeiroLocalLibrary"
    static let worksFolderName = "Works"
    static let importInboxFolderName = "Import"

    /// AVFoundation 与 C11 Audio DSP 原生支持的纯音频扩展名。
    static let playableAudioExtensions: Set<String> = [
        "mp3", "wav", "flac", "m4a", "aac", "alac", "aiff", "aif"
    ]

    /// 系统音频管线不原生解码的格式（导入时过滤并累计跳过数量）。
    static let unsupportedAudioExtensions: Set<String> = [
        "ogg", "opus", "wma"
    ]

    static let subtitleExtensions: Set<String> = [
        "lrc", "srt", "vtt", "txt"
    ]

    static let imageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "webp", "bmp"
    ]

    static func normalizedExtension(for url: URL) -> String {
        url.pathExtension.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func isPlayableAudioExtension(_ ext: String) -> Bool {
        playableAudioExtensions.contains(ext.lowercased())
    }

    static func isUnsupportedAudioExtension(_ ext: String) -> Bool {
        unsupportedAudioExtensions.contains(ext.lowercased())
    }

    static func isSubtitleExtension(_ ext: String) -> Bool {
        subtitleExtensions.contains(ext.lowercased())
    }

    static func isImageExtension(_ ext: String) -> Bool {
        imageExtensions.contains(ext.lowercased())
    }

    static let archiveExtensions: Set<String> = [
        "zip", "rar", "7z",
        "tar", "gz", "tgz", "xz", "txz", "lzma",
        "lzh", "lha", "cab", "iso",
        "cbz", "cbr", "cb7", "zipx"
    ]

    static func isArchiveExtension(_ ext: String) -> Bool {
        archiveExtensions.contains(ext.lowercased())
    }

    static func isIgnoredJunkComponent(_ component: String) -> Bool {
        component == "__MACOSX"
            || component == ".DS_Store"
            || component == "Thumbs.db"
            || component == "desktop.ini"
            || component.hasPrefix("._")
    }
}

enum LocalWorksOrder: String, CaseIterable, Identifiable, Sendable {
    case importedAt
    case title
    case totalBytes
    case duration

    var id: String { rawValue }

    var menuLabel: String {
        switch self {
        case .importedAt: "导入日期"
        case .title: "标题"
        case .totalBytes: "体积"
        case .duration: "时长"
        }
    }
}

// MARK: - 持久化目录节点

struct LocalTrackNodeRecord: Codable, Hashable, Sendable {
    enum Kind: String, Codable, Hashable, Sendable {
        case folder
        case audio
        case subtitle
        case image
        case unsupportedAudio
        case other
    }

    let kind: Kind
    let title: String
    /// 相对于 `Works/<localUUID>/Files/` 的归一化路径；目录节点为目录路径，叶节点为文件路径。
    let relativePath: String
    let byteCount: Int64
    let duration: Double?
    let formatHint: String?
    var children: [LocalTrackNodeRecord]?

    var isFolder: Bool { kind == .folder }

    func totalDurationSeconds() -> Double {
        switch kind {
        case .audio: return duration ?? 0
        case .folder: return (children ?? []).reduce(0) { $0 + $1.totalDurationSeconds() }
        default: return 0
        }
    }

    func toTrackNode(localUUID: UUID, filesRootURL: URL) -> TrackNode? {
        let stableHash = "local/\(localUUID.uuidString)/\(relativePath)"
        switch kind {
        case .folder:
            let childNodes = (children ?? []).compactMap {
                $0.toTrackNode(localUUID: localUUID, filesRootURL: filesRootURL)
            }
            return try? TrackNode(
                type: .folder,
                title: title,
                hash: stableHash,
                children: childNodes
            )
        case .audio:
            let fileURL = filesRootURL.appendingPathComponent(relativePath, isDirectory: false)
            return try? TrackNode(
                type: .audio,
                title: title,
                hash: stableHash,
                mediaStreamUrl: fileURL.absoluteString,
                size: Int(clamping: byteCount),
                duration: duration,
                formatHint: formatHint
            )
        case .subtitle:
            let fileURL = filesRootURL.appendingPathComponent(relativePath, isDirectory: false)
            return try? TrackNode(
                type: .text,
                title: title,
                hash: stableHash,
                mediaStreamUrl: fileURL.absoluteString,
                size: Int(clamping: byteCount),
                formatHint: formatHint
            )
        case .image:
            let fileURL = filesRootURL.appendingPathComponent(relativePath, isDirectory: false)
            return try? TrackNode(
                type: .image,
                title: title,
                hash: stableHash,
                mediaStreamUrl: fileURL.absoluteString,
                size: Int(clamping: byteCount),
                formatHint: formatHint
            )
        case .unsupportedAudio, .other:
            return try? TrackNode(
                type: .other,
                title: title,
                hash: stableHash,
                size: Int(clamping: byteCount),
                formatHint: formatHint
            )
        }
    }
}

// MARK: - 作品元数据与清单记录

struct LocalDLsiteMetadata: Codable, Equatable, Hashable, Sendable {
    var rjCode: String
    var title: String?
    var circleName: String?
    var voiceActors: [String]
    var tagNames: [String]
    var ageRating: String?
    var releaseDate: String?
    var price: Int?
    var officialPrice: Int?
    var isOnSale: Bool?
    var discountRate: Int?
    var rating: Double?
    var rateCount: Int?
    var reviewCount: Int? = nil
    var dlCount: Int?
    var remoteCoverURLString: String?
    var downloadedCoverData: Data?

    enum CodingKeys: String, CodingKey {
        case rjCode, title, circleName, voiceActors, tagNames, ageRating, releaseDate
        case price, officialPrice, isOnSale, discountRate, rating, rateCount, reviewCount, dlCount
        case remoteCoverURLString
    }
}

struct LocalWorkRecord: Codable, Identifiable, Equatable, Hashable, Sendable {
    let localUUID: UUID
    var title: String
    /// 原始目录名或压缩包名，作为未绑定 RJ 或解除关联时的标题兜底。
    var localFallbackTitle: String
    var rjCode: String?
    var importedAt: Date
    var totalBytes: Int64
    var totalDurationSeconds: Int
    var audioTrackCount: Int
    var subtitleCount: Int
    var skippedUnsupportedAudioCount: Int
    /// 相对于 `Works/<localUUID>/` 的封面文件路径（含包内提取图与远端持久化封面）。
    var localCoverRelativePath: String?
    var remoteCoverURLString: String?
    var circleName: String?
    var voiceActors: [String]
    var tagNames: [String]
    var releaseDate: String?
    var price: Int?
    var officialPrice: Int?
    var isOnSale: Bool?
    var discountRate: Int?
    var ageRating: String?
    var rating: Double?
    var rateCount: Int?
    var reviewCount: Int? = nil
    var dlCount: Int?
    var tree: [LocalTrackNodeRecord]

    var id: UUID { localUUID }

    var hasRJ: Bool {
        guard let rjCode else { return false }
        return !rjCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// 所有本地导入作品一律使用由 `localUUID` 稳定派生的专属负 ID，与主站正数 ID 物理隔离，
    /// 避免在继续收听、关联作品与播放历史中与主站同 RJ 作品撞车或互相劫持；RJ 编号保存在 `rjCode` / `sourceId`。
    var effectiveWorkID: Int {
        Self.fallbackNegativeID(for: localUUID)
    }

    /// 绑定 RJ 对应的正数 ID；仅用于在删除本地作品时按 `local/` 音轨前缀清理正数 ID 续播快照。
    var legacyRJNumericID: Int? {
        if let code = rjCode?.trimmingCharacters(in: .whitespacesAndNewlines),
           code.count >= 8,
           let parsed = Int(code.dropFirst(2)),
           parsed > 0 {
            return parsed
        }
        return nil
    }

    static func fallbackNegativeID(for uuid: UUID) -> Int {
        let digest = SHA256.hash(data: Data(uuid.uuidString.utf8))
        let prefixValue = digest.withUnsafeBytes { raw -> UInt32 in
            let b0 = UInt32(raw[0])
            let b1 = UInt32(raw[1])
            let b2 = UInt32(raw[2])
            let b3 = UInt32(raw[3])
            return (b0 << 24) | (b1 << 16) | (b2 << 8) | b3
        }
        let magnitude = Int(prefixValue % 1_000_000_000) + 100_000
        return -magnitude
    }

    func workDirectoryURL(worksRootURL: URL) -> URL {
        worksRootURL.appendingPathComponent(localUUID.uuidString, isDirectory: true)
    }

    func filesDirectoryURL(worksRootURL: URL) -> URL {
        workDirectoryURL(worksRootURL: worksRootURL).appendingPathComponent("Files", isDirectory: true)
    }

    func coverURL(worksRootURL: URL) -> URL? {
        let workDir = workDirectoryURL(worksRootURL: worksRootURL)
        let isStalePlaceholderRemote = ExternalDLsiteArtwork.isPlaceholderImageURLString(remoteCoverURLString)
        if let rel = localCoverRelativePath, !rel.isEmpty {
            let skipPollutedRemoteCover = isStalePlaceholderRemote && rel == "dlsite_cover.jpg"
            if !skipPollutedRemoteCover {
                let localURL = workDir.appendingPathComponent(rel, isDirectory: false)
                if FileManager.default.fileExists(atPath: localURL.path) {
                    return localURL
                }
            }
        }
        if isStalePlaceholderRemote {
            if let fallbackLocal = firstImageRelativePath(in: tree) {
                let candidateURL = workDir.appendingPathComponent("Files/\(fallbackLocal)", isDirectory: false)
                if FileManager.default.fileExists(atPath: candidateURL.path) {
                    return candidateURL
                }
            }
            let embeddedURL = workDir.appendingPathComponent("embedded_cover.jpg", isDirectory: false)
            if FileManager.default.fileExists(atPath: embeddedURL.path) {
                return embeddedURL
            }
            return nil
        }
        if let remote = remoteCoverURLString, !remote.isEmpty,
           let url = ExternalDLsiteArtwork.normalizedRemoteImageURL(remote) {
            return url
        }
        return nil
    }

    func firstImageRelativePath(in nodes: [LocalTrackNodeRecord]) -> String? {
        for node in nodes {
            if node.kind == .image { return node.relativePath }
            if node.isFolder, let found = firstImageRelativePath(in: node.children ?? []) {
                return found
            }
        }
        return nil
    }

    func preferredArtworkURLString(worksRootURL: URL) -> String? {
        if let local = coverURL(worksRootURL: worksRootURL)?.absoluteString {
            return local
        }
        return ExternalDLsiteArtwork.normalizedRemoteImageURL(remoteCoverURLString)?.absoluteString
    }

    func toTrackNodes(worksRootURL: URL) -> [TrackNode] {
        let root = filesDirectoryURL(worksRootURL: worksRootURL)
        return tree.compactMap { $0.toTrackNode(localUUID: localUUID, filesRootURL: root) }
    }

    func toWork() -> Work {
        let extMeta: ExternalWorkMetadata? = hasRJ ? ExternalWorkMetadata(
            price: price,
            officialPrice: officialPrice,
            isOnSale: isOnSale ?? false,
            discountRate: discountRate,
            rating: rating,
            ratingCount: rateCount,
            reviewCount: reviewCount,
            salesCount: dlCount,
            releaseDate: releaseDate,
            publishedDate: nil,
            updatedDate: nil,
            sourceModifiedAt: importedAt,
            genres: tagNames,
            audioChapters: [],
            categories: [],
            creators: [],
            circleName: circleName,
            voiceActors: voiceActors,
            ageRating: ageRating,
            totalDurationSeconds: totalDurationSeconds,
            hasCatalogEnrichment: true,
            localizedVariants: [:]
        ) : nil
        return Work.localImported(
            id: effectiveWorkID,
            title: title,
            sourceId: rjCode,
            circleName: circleName,
            voiceActors: voiceActors,
            tagNames: tagNames,
            age: ageRating,
            releaseDate: releaseDate,
            price: price,
            rateAverage: rating,
            rateCount: rateCount,
            reviewCount: reviewCount,
            dlCount: dlCount,
            duration: totalDurationSeconds > 0 ? totalDurationSeconds : nil,
            hasSubtitle: subtitleCount > 0,
            externalMetadata: extMeta
        )
    }

    var needsDLsiteMetadataBackfill: Bool {
        guard hasRJ else { return false }
        return (circleName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false)
            || voiceActors.isEmpty
            || tagNames.isEmpty
            || price == nil
            || rating == nil
            || rateCount == nil
            || reviewCount == nil
            || dlCount == nil
            || (ageRating?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false)
    }

    mutating func applyDLsiteMetadata(_ meta: LocalDLsiteMetadata) {
        let switchingRJ = rjCode?.uppercased() != meta.rjCode.uppercased()
        rjCode = meta.rjCode
        if let nextTitle = meta.title?.trimmingCharacters(in: .whitespacesAndNewlines), !nextTitle.isEmpty {
            title = nextTitle
        } else if switchingRJ {
            title = localFallbackTitle
        }
        circleName = meta.circleName?.trimmingCharacters(in: .whitespacesAndNewlines)
        voiceActors = meta.voiceActors
        tagNames = meta.tagNames
        ageRating = meta.ageRating
        releaseDate = meta.releaseDate
        price = meta.price
        officialPrice = meta.officialPrice
        isOnSale = meta.isOnSale
        discountRate = meta.discountRate
        rating = meta.rating
        rateCount = meta.rateCount
        reviewCount = meta.reviewCount
        dlCount = meta.dlCount
        remoteCoverURLString = meta.remoteCoverURLString
    }

    /// 后台静默补全时仅填补空缺字段与最新指标，不覆盖已有有效展示信息。
    mutating func mergingDLsiteMetadata(_ meta: LocalDLsiteMetadata) -> Bool {
        guard rjCode?.uppercased() == meta.rjCode.uppercased() else { return false }
        let before = self
        if let nextTitle = meta.title?.trimmingCharacters(in: .whitespacesAndNewlines),
           !nextTitle.isEmpty,
           title == localFallbackTitle || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            title = nextTitle
        }
        if circleName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false,
           let nextCircle = meta.circleName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !nextCircle.isEmpty {
            circleName = nextCircle
        }
        if voiceActors.isEmpty && !meta.voiceActors.isEmpty {
            voiceActors = meta.voiceActors
        }
        if tagNames.isEmpty && !meta.tagNames.isEmpty {
            tagNames = meta.tagNames
        }
        if ageRating?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false,
           let nextAge = meta.ageRating?.trimmingCharacters(in: .whitespacesAndNewlines),
           !nextAge.isEmpty {
            ageRating = nextAge
        }
        if releaseDate?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false,
           let nextDate = meta.releaseDate, !nextDate.isEmpty {
            releaseDate = nextDate
        }
        if let nextPrice = meta.price { price = nextPrice }
        if let nextOfficial = meta.officialPrice { officialPrice = nextOfficial }
        if let nextSale = meta.isOnSale { isOnSale = nextSale }
        if let nextDiscount = meta.discountRate { discountRate = nextDiscount }
        if let nextRating = meta.rating { rating = nextRating }
        if let nextRateCount = meta.rateCount { rateCount = nextRateCount }
        if let nextReviewCount = meta.reviewCount { reviewCount = nextReviewCount }
        if let nextDLCount = meta.dlCount { dlCount = nextDLCount }
        if remoteCoverURLString?.isEmpty != false, let nextCover = meta.remoteCoverURLString, !nextCover.isEmpty {
            remoteCoverURLString = nextCover
        }
        return self != before
    }

    mutating func clearRJAssociation() {
        rjCode = nil
        title = localFallbackTitle
        circleName = nil
        voiceActors = []
        tagNames = []
        ageRating = nil
        releaseDate = nil
        price = nil
        officialPrice = nil
        isOnSale = nil
        discountRate = nil
        rating = nil
        rateCount = nil
        reviewCount = nil
        dlCount = nil
        remoteCoverURLString = nil
    }
}

// MARK: - 跨版本沙盒路径重定位

enum LocalAudioPathResolver {
    private static let marker = "/\(LocalAudioSource.libraryFolderName)/\(LocalAudioSource.worksFolderName)/"

    static func defaultWorksDirectory() -> URL? {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory,
                                                        in: .userDomainMask).first else {
            return nil
        }
        return appSupport
            .appendingPathComponent(LocalAudioSource.libraryFolderName, isDirectory: true)
            .appendingPathComponent(LocalAudioSource.worksFolderName, isDirectory: true)
    }

    /// 当 iOS 应用更新导致沙盒容器 UUID 变化时，自动按库内相对后缀重定位到现行路径。
    static func resolveExistingPath(_ storedPath: String?,
                                    worksDirectory: URL? = defaultWorksDirectory()) -> String? {
        guard let storedPath, !storedPath.isEmpty else { return nil }
        let fm = FileManager.default
        if fm.fileExists(atPath: storedPath) {
            return storedPath
        }
        guard let worksDirectory,
              let range = storedPath.range(of: marker) else {
            return nil
        }
        let suffix = String(storedPath[range.upperBound...])
        guard !suffix.isEmpty else { return nil }
        let rebased = worksDirectory.appendingPathComponent(suffix, isDirectory: false).path
        return fm.fileExists(atPath: rebased) ? rebased : nil
    }

    /// 校验并重定位位于本地作品库 `Works/` 沙盒内的常规文件 `file://` 地址。
    static func resolveAllowedWorksFileURL(_ url: URL, extraRoot: URL? = nil) -> URL? {
        guard url.isFileURL else { return nil }
        var allowedRoots: [String] = []
        if let extraRoot {
            allowedRoots.append(extraRoot.standardizedFileURL.resolvingSymlinksInPath().path + "/")
        }
        if let defaultWorks = defaultWorksDirectory() {
            let path = defaultWorks.standardizedFileURL.resolvingSymlinksInPath().path + "/"
            if !allowedRoots.contains(path) {
                allowedRoots.append(path)
            }
        }
        let candidatePath = resolveExistingPath(url.path, worksDirectory: extraRoot)
            ?? resolveExistingPath(url.path)
            ?? url.path
        let canonical = URL(fileURLWithPath: candidatePath).standardizedFileURL.resolvingSymlinksInPath().path
        var isDirectory: ObjCBool = false
        guard allowedRoots.contains(where: { canonical.hasPrefix($0) }),
              FileManager.default.fileExists(atPath: canonical, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            return nil
        }
        return URL(fileURLWithPath: canonical)
    }
}
