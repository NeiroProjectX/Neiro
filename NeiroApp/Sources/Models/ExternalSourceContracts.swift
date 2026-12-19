import Foundation

// MARK: - 来源描述与能力

/// 外部音源的稳定描述：来源标识、实例标识、显示名、基址与能力集合。
/// `providerID` 与 `instanceID` 分开，使同一种后端（如 AList）的多个实例互不共享身份。
struct ExternalSourceDescriptor: Hashable, Sendable, Codable {
    let providerID: String
    let instanceID: String
    let displayName: String
    /// 界面短名，用于卡片角标；与 `displayName` 分开以免长名挤压标题。
    let badgeName: String
    let baseURL: URL
    let capabilities: SourceCapabilities

    /// `providerID|instanceID`，用于跨实例隔离。
    var identityKey: String { "\(providerID)|\(instanceID)" }
}

/// 来源能力声明，集中描述数据源支持的检索、播放与账户功能。
struct SourceCapabilities: Sendable, Equatable, Hashable, Codable {
    var canSearch: Bool
    var canBrowseWork: Bool
    var canShowCover: Bool
    var canPlayOnline: Bool
    var supportsByteRangeCache: Bool
    var supportsAudioEffects: Bool
    var supportsHistory: Bool
    var supportsResume: Bool
    var supportsDownload: Bool
    var canUseAsmrAccountActions: Bool
    var canBrowseRelatedWorks: Bool
    var canNavigateEntities: Bool
    /// 媒体是否为渐进式（AVPlayer 可直接播放并 seek）；HLS 源为 false。
    var supportsProgressiveDownload: Bool
    /// 是否需要每次播放前重新解析媒体地址（签名或代理重定向）。
    var requiresPerPlaybackMediaResolution: Bool
    /// 是否需要注入自定义请求头才能取到媒体。
    var requiresCustomMediaHeaders: Bool

    /// 只读外源默认能力集：支持搜索、详情与在线播放，禁用账户及本地持久化操作。
    static let readOnlyExternal = SourceCapabilities(
        canSearch: true,
        canBrowseWork: true,
        canShowCover: true,
        canPlayOnline: true,
        supportsByteRangeCache: false,
        supportsAudioEffects: false,
        supportsHistory: false,
        supportsResume: false,
        supportsDownload: false,
        canUseAsmrAccountActions: false,
        canBrowseRelatedWorks: false,
        canNavigateEntities: false,
        supportsProgressiveDownload: true,
        requiresPerPlaybackMediaResolution: false,
        requiresCustomMediaHeaders: false
    )

    /// asmr.one 主线能力：全部账户动作与本地状态可用。
    static let asmrOne = SourceCapabilities(
        canSearch: true,
        canBrowseWork: true,
        canShowCover: true,
        canPlayOnline: true,
        supportsByteRangeCache: true,
        supportsAudioEffects: true,
        supportsHistory: true,
        supportsResume: true,
        supportsDownload: false,
        canUseAsmrAccountActions: true,
        canBrowseRelatedWorks: true,
        canNavigateEntities: true,
        supportsProgressiveDownload: true,
        requiresPerPlaybackMediaResolution: false,
        requiresCustomMediaHeaders: true
    )
}

// MARK: - 外部作品的增强元数据

enum ExternalSourceTaxonomy: String, Hashable, Sendable {
    case category, cv, circle
}

/// 词条 ID 只在自己的来源与分类法内有效，不能交给主站实体接口。
struct SourceEntityRef: Hashable, Sendable, Identifiable {
    let descriptor: ExternalSourceDescriptor
    let taxonomy: ExternalSourceTaxonomy
    let termID: Int
    let name: String
    let slug: String

    var id: String { "\(descriptor.identityKey)|\(taxonomy.rawValue)|\(termID)" }
}

enum ExternalSourceSortOrder: String, CaseIterable, Hashable, Sendable {
    case latest, latestRelease, oldestRelease, latestUpload, titleAsc, titleDesc, trending, popular, topRated, relevance, longest, mostViewed, mostCommented, random

    var displayName: String {
        switch self {
        case .latest: return "最新"
        case .latestRelease: return "最新发布"
        case .oldestRelease: return "最早发布"
        case .latestUpload: return "最新上传"
        case .titleAsc: return "标题 A-Z"
        case .titleDesc: return "标题 Z-A"
        case .trending: return "急上升"
        case .popular: return "人气"
        case .topRated: return "高评价"
        case .relevance: return "相关度"
        case .longest: return "最长"
        case .mostViewed: return "最多观看"
        case .mostCommented: return "最多评论"
        case .random: return "随机"
        }
    }

    var supportsSortDirection: Bool {
        switch self {
        case .random, .oldestRelease, .titleAsc, .titleDesc, .mostCommented, .relevance:
            return false
        default:
            return true
        }
    }
}

enum ExternalSourceSortDirection: String, CaseIterable, Hashable, Sendable {
    case desc, asc

    var label: String { self == .asc ? "升序" : "降序" }
}

/// 排序附加的时间窗口（部分外源支持按周/月/半年/年过滤观看或评论排行）。
enum ExternalSourceSortTimeRange: String, CaseIterable, Hashable, Sendable {
    case all, recent, week, twoWeeks, month, sixMonths, year

    var displayName: String {
        switch self {
        case .all: return "全部时间"
        case .recent: return "近期"
        case .week: return "本周"
        case .twoWeeks: return "两周"
        case .month: return "本月"
        case .sixMonths: return "半年"
        case .year: return "今年"
        }
    }

    var japaneseAsmrQueryValue: String? {
        switch self {
        case .all: return nil
        case .recent: return "recent"
        case .week: return "week"
        case .twoWeeks: return "2_weeks"
        case .month: return "month"
        case .sixMonths: return "6_months"
        case .year: return "year"
        }
    }
}

/// 外部音源按年/月归档浏览的条件（`month == nil` 表示整年）。
struct ExternalSourceArchiveMonth: Hashable, Sendable {
    let year: Int
    let month: Int?

    init?(year: Int, month: Int? = nil) {
        guard (2018...2100).contains(year) else { return nil }
        if let month {
            guard (1...12).contains(month) else { return nil }
        }
        self.year = year
        self.month = month
    }

    var pathPrefix: String {
        if let month {
            return String(format: "/date/%04d/%02d/", year, month)
        }
        return String(format: "/date/%04d/", year)
    }

    var shortLabel: String {
        if let month {
            return String(format: "%04d/%02d", year, month)
        }
        return String(format: "%04d", year)
    }
}

/// JASMR 高级多维筛选条件（上传日期、时长区间、年龄分级与搜索曲目开关）。
struct ExternalJasmrFilterOptions: Hashable, Sendable {
    enum UploadDate: String, CaseIterable, Hashable, Sendable {
        case alltime, week, month, year

        var displayName: String {
            switch self {
            case .alltime: return "全部时间"
            case .week: return "本周"
            case .month: return "本月"
            case .year: return "今年"
            }
        }
    }

    static let unlimitedMaxDurationMinutes = 6000
    static let minDurationPresets = [0, 10, 30, 60, 120, 180, 300]
    static let maxDurationPresets = [unlimitedMaxDurationMinutes, 300, 180, 120, 60, 30, 10]
    static let defaultFilter = ExternalJasmrFilterOptions()

    var uploadDate: UploadDate = .alltime
    var minDurationMinutes: Int = 0
    var maxDurationMinutes: Int = ExternalJasmrFilterOptions.unlimitedMaxDurationMinutes
    var includeAllAges: Bool = true
    var includeR15: Bool = true
    var includeR18: Bool = true
    var searchTracks: Bool = false

    static func durationPresetLabel(minutes: Int, isMaxLimit: Bool = false) -> String {
        if isMaxLimit && minutes >= unlimitedMaxDurationMinutes { return "无" }
        switch minutes {
        case 0: return "无"
        case 10: return "10 分钟"
        case 30: return "30 分钟"
        case 60: return "1 小时"
        case 120: return "2 小时"
        case 180: return "3 小时"
        case 300: return "5 小时"
        default: return "\(minutes)m"
        }
    }
}

/// 外部音源作品的多语言文本视图（同作品音频下即时切换标题、标签与章节）。
enum ExternalSourceContentLanguage: String, CaseIterable, Hashable, Sendable {
    case japanese, chinese, english

    var displayName: String {
        switch self {
        case .japanese: return "日文"
        case .chinese: return "中文"
        case .english: return "英文"
        }
    }
}

struct ExternalLocalizedVariant: Hashable, Sendable {
    let language: ExternalSourceContentLanguage
    let title: String
    let genres: [String]
    let audioChapters: [ExternalAudioChapter]
    let circleName: String?
    let voiceActors: [String]
}

/// 一次列表请求的完整位置；排序与筛选条件随分页、缓存和重试一起传递。
struct ExternalSourceListRequest: Hashable, Sendable {
    let keyword: String
    let tagQuery: String?
    let directory: String?
    let category: SourceEntityRef?
    let entity: SourceEntityRef?
    let sortOrder: ExternalSourceSortOrder
    let sortDirection: ExternalSourceSortDirection
    let sortTimeRange: ExternalSourceSortTimeRange
    let archiveMonth: ExternalSourceArchiveMonth?
    let jasmrFilters: ExternalJasmrFilterOptions?
    let page: Int
    let pageSize: Int

    init(keyword: String = "", tagQuery: String? = nil, directory: String? = nil,
         category: SourceEntityRef? = nil, entity: SourceEntityRef? = nil,
         sortOrder: ExternalSourceSortOrder = .latest,
         sortDirection: ExternalSourceSortDirection = .desc,
         sortTimeRange: ExternalSourceSortTimeRange = .all,
         archiveMonth: ExternalSourceArchiveMonth? = nil,
         jasmrFilters: ExternalJasmrFilterOptions? = nil,
         page: Int, pageSize: Int) {
        self.keyword = keyword
        self.tagQuery = tagQuery
        self.directory = directory
        self.category = category
        self.entity = entity
        self.sortOrder = sortOrder
        self.sortDirection = sortDirection
        self.sortTimeRange = sortTimeRange
        self.archiveMonth = archiveMonth
        self.jasmrFilters = jasmrFilters
        self.page = page
        self.pageSize = pageSize
    }
}

/// 章节保留整段音频的原始时间轴，不生成重复的完整音轨。
struct ExternalAudioChapter: Hashable, Sendable {
    let title: String
    let startTime: Double
    /// 多音轨作品必须明确绑定；旧站未提供绑定时只允许唯一音轨。
    let rawTrackKey: String?

    init(title: String, startTime: Double, rawTrackKey: String? = nil) {
        self.title = title
        self.startTime = startTime
        self.rawTrackKey = rawTrackKey
    }
}

/// 外部来源的增强元数据：只承载来源真实提供且界面可直接展示的字段。
/// 缺失即为 nil，界面据此决定是否展示对应区域，不伪造任何数值。
struct ExternalWorkMetadata: Hashable, Sendable {
    /// 当前价格（日元）；免费作品为 0。
    let price: Int?
    /// 原价（日元）；仅在打折时与 `price` 不同。
    let officialPrice: Int?
    let isOnSale: Bool
    /// 折扣百分比。
    let discountRate: Int?
    /// 评分（5 分制，两位小数）。
    let rating: Double?
    let ratingCount: Int?
    let reviewCount: Int?
    let salesCount: Int?
    /// 发售日期文本，原样展示不做解析。
    let releaseDate: String?
    /// 来源站点的发布或上传日期，与商品发售日期分开记录。
    let publishedDate: String?
    /// 网页明确提供的更新时间，可只有日期，不补造时分或时区。
    let updatedDate: String?
    /// 源站目录对象自身的最后修改时间；用于目录行，缺失或无法解析时为 nil。
    let sourceModifiedAt: Date?
    /// 来源自带的标签名；无标签时为空数组。
    let genres: [String]
    /// 来源明确提供的整段音频章节，按开始时间排列。
    let audioChapters: [ExternalAudioChapter]
    let categories: [SourceEntityRef]
    let creators: [SourceEntityRef]
    /// DLsite 社团名、声优名单、年龄分级与音频总时长（秒）；缺失为 nil/空。
    let circleName: String?
    let voiceActors: [String]
    let ageRating: String?
    let totalDurationSeconds: Int?
    let hasCatalogEnrichment: Bool
    let localizedVariants: [ExternalSourceContentLanguage: ExternalLocalizedVariant]

    var availableContentLanguages: [ExternalSourceContentLanguage] {
        ExternalSourceContentLanguage.allCases.filter { localizedVariants[$0] != nil }
    }

    func resolvedVariant(for language: ExternalSourceContentLanguage) -> ExternalLocalizedVariant? {
        localizedVariants[language]
            ?? localizedVariants[.chinese]
            ?? localizedVariants[.japanese]
            ?? localizedVariants[.english]
    }

    func withAudioChapters(_ chapters: [ExternalAudioChapter]) -> ExternalWorkMetadata {
        ExternalWorkMetadata(
            price: price,
            officialPrice: officialPrice,
            isOnSale: isOnSale,
            discountRate: discountRate,
            rating: rating,
            ratingCount: ratingCount,
            reviewCount: reviewCount,
            salesCount: salesCount,
            releaseDate: releaseDate,
            publishedDate: publishedDate,
            updatedDate: updatedDate,
            sourceModifiedAt: sourceModifiedAt,
            genres: genres,
            audioChapters: chapters,
            categories: categories,
            creators: creators,
            circleName: circleName,
            voiceActors: voiceActors,
            ageRating: ageRating,
            totalDurationSeconds: totalDurationSeconds,
            hasCatalogEnrichment: hasCatalogEnrichment,
            localizedVariants: localizedVariants
        )
    }

    /// 只提供部分字段的构造入口：站点标签随列表响应到达，价格类字段由详情补齐。
    init(price: Int? = nil,
         officialPrice: Int? = nil,
         isOnSale: Bool = false,
         discountRate: Int? = nil,
         rating: Double? = nil,
         ratingCount: Int? = nil,
         reviewCount: Int? = nil,
         salesCount: Int? = nil,
         releaseDate: String? = nil,
         publishedDate: String? = nil,
         updatedDate: String? = nil,
         sourceModifiedAt: Date? = nil,
         genres: [String] = [],
         audioChapters: [ExternalAudioChapter] = [],
         categories: [SourceEntityRef] = [],
         creators: [SourceEntityRef] = [],
         circleName: String? = nil,
         voiceActors: [String] = [],
         ageRating: String? = nil,
         totalDurationSeconds: Int? = nil,
         hasCatalogEnrichment: Bool = false,
         localizedVariants: [ExternalSourceContentLanguage: ExternalLocalizedVariant] = [:]) {
        self.price = price
        self.officialPrice = officialPrice
        self.isOnSale = isOnSale
        self.discountRate = discountRate
        self.rating = rating
        self.ratingCount = ratingCount
        self.reviewCount = reviewCount
        self.salesCount = salesCount
        self.releaseDate = releaseDate
        self.publishedDate = publishedDate
        self.updatedDate = updatedDate
        self.sourceModifiedAt = sourceModifiedAt
        self.genres = genres
        self.audioChapters = audioChapters
        self.categories = categories
        self.creators = creators
        self.circleName = circleName
        self.voiceActors = voiceActors
        self.ageRating = ageRating
        self.totalDurationSeconds = totalDurationSeconds
        self.hasCatalogEnrichment = hasCatalogEnrichment
        self.localizedVariants = localizedVariants
    }

    /// 是否含详情增强字段；目录修改时间由目录行展示，不能单独撑出空的详情区域。
    var hasContent: Bool {
        price != nil || rating != nil || ratingCount != nil || reviewCount != nil
            || salesCount != nil || releaseDate != nil || publishedDate != nil || updatedDate != nil
            || !genres.isEmpty || !categories.isEmpty || !creators.isEmpty
            || circleName != nil || !voiceActors.isEmpty || ageRating != nil || totalDurationSeconds != nil
            || !audioChapters.isEmpty || !localizedVariants.isEmpty
    }

    /// 供外源详情与卡片统一展示：社团/声优/分级/发售日/总时长等目录级字段。
    var hasRichCatalogFields: Bool {
        circleName != nil || !voiceActors.isEmpty || ageRating != nil || releaseDate != nil || totalDurationSeconds != nil
    }

    /// 打折时展示「原价」，未打折或原价不高于现价时返回 nil。
    var strikethroughPrice: Int? {
        guard isOnSale, let official = officialPrice, let current = price,
              official > current else { return nil }
        return official
    }
}

// MARK: - 三层身份

/// 外源身份按原始 UTF-8 区分；编码只用于身份与缓存，不能回写 raw 字段、请求或显示名。
enum ExternalSourceIdentity {
    private static let hexDigits = Array("0123456789ABCDEF".utf8)

    static func keyComponent(_ raw: String) -> String {
        var encoded: [UInt8] = []
        encoded.reserveCapacity(raw.utf8.count)
        for byte in raw.utf8 {
            if (0x20...0x7E).contains(byte), byte != 0x25, byte != 0x7C {
                encoded.append(byte)
            } else {
                encoded.append(0x25)
                encoded.append(hexDigits[Int(byte >> 4)])
                encoded.append(hexDigits[Int(byte & 0x0F)])
            }
        }
        return String(decoding: encoded, as: UTF8.self)
    }
}

/// 作品级挂载身份：同一 provider/实例下的稳定作品引用。
struct SourceWorkRef: Hashable, Sendable, Codable {
    let descriptor: ExternalSourceDescriptor
    let rawWorkKey: String

    var identityKey: String { "\(descriptor.identityKey)|work|\(ExternalSourceIdentity.keyComponent(rawWorkKey))" }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.descriptor == rhs.descriptor
            && ExternalSourceIdentity.keyComponent(lhs.rawWorkKey) == ExternalSourceIdentity.keyComponent(rhs.rawWorkKey)
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(descriptor)
        hasher.combine(ExternalSourceIdentity.keyComponent(rawWorkKey))
    }
}

/// 轨道级挂载身份：同一作品下的稳定轨道引用。
struct SourceTrackRef: Hashable, Sendable, Codable {
    let work: SourceWorkRef
    let rawTrackKey: String

    var identityKey: String { "\(work.identityKey)|track|\(ExternalSourceIdentity.keyComponent(rawTrackKey))" }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.work == rhs.work
            && ExternalSourceIdentity.keyComponent(lhs.rawTrackKey) == ExternalSourceIdentity.keyComponent(rhs.rawTrackKey)
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(work)
        hasher.combine(ExternalSourceIdentity.keyComponent(rawTrackKey))
    }
}

/// 挂在作品上的来源身份。虚拟整数 ID 只用于兼容既有模型，不承担来源语义。
struct SourceMountIdentity: Hashable, Sendable, Codable {
    let providerID: String
    let instanceID: String
    let rawWorkKey: String
    let catalogRJ: String?
    let sourcePageURL: URL?
    let coverURL: URL?
    /// 展示用作品名，由 provider 清洗站点命名后提供；缺失时回退原始键。
    let displayTitle: String?
    /// 展示用来源短名；缺失时回退 provider 标识。
    let sourceBadge: String?

    init(providerID: String,
         instanceID: String,
         rawWorkKey: String,
         catalogRJ: String?,
         sourcePageURL: URL?,
         coverURL: URL?,
         displayTitle: String? = nil,
         sourceBadge: String? = nil) {
        self.providerID = providerID
        self.instanceID = instanceID
        self.rawWorkKey = rawWorkKey
        self.catalogRJ = catalogRJ
        self.sourcePageURL = sourcePageURL
        self.coverURL = coverURL
        self.displayTitle = displayTitle
        self.sourceBadge = sourceBadge
    }

    var identityKey: String { "\(providerID)|\(instanceID)|work|\(ExternalSourceIdentity.keyComponent(rawWorkKey))" }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.providerID == rhs.providerID && lhs.instanceID == rhs.instanceID
            && ExternalSourceIdentity.keyComponent(lhs.rawWorkKey) == ExternalSourceIdentity.keyComponent(rhs.rawWorkKey)
            && lhs.catalogRJ == rhs.catalogRJ && lhs.sourcePageURL == rhs.sourcePageURL
            && lhs.coverURL == rhs.coverURL && lhs.displayTitle == rhs.displayTitle && lhs.sourceBadge == rhs.sourceBadge
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(providerID)
        hasher.combine(instanceID)
        hasher.combine(ExternalSourceIdentity.keyComponent(rawWorkKey))
        hasher.combine(catalogRJ)
        hasher.combine(sourcePageURL)
        hasher.combine(coverURL)
        hasher.combine(displayTitle)
        hasher.combine(sourceBadge)
    }

    /// 界面展示名：优先清洗后的标题，回退原始键的最后一段。
    var presentedTitle: String {
        if let displayTitle, !displayTitle.isEmpty { return displayTitle }
        return rawWorkKey.utf8.split(separator: 0x2F).last.map { String(decoding: $0, as: UTF8.self) } ?? rawWorkKey
    }

    /// 角标短名：优先来源声明的品牌短名，回退 provider 标识。
    var presentedBadge: String {
        if let sourceBadge, !sourceBadge.isEmpty { return sourceBadge }
        return providerID
    }

    /// 章节等细节头部的全大写完整域名（与主页切源列表展示名保持一致）。
    var presentedDomainName: String {
        let key = "\(providerID)|\(instanceID)"
        let resolved = ExternalSourceID.displayName(for: key)
        if resolved != key { return resolved }
        let cleanInstance = instanceID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanInstance.isEmpty { return cleanInstance.uppercased() }
        return presentedBadge.uppercased()
    }

    /// 与描述符比较，用于校验 provider 返回的作品确实属于请求的来源。
    func belongs(to descriptor: ExternalSourceDescriptor) -> Bool {
        providerID == descriptor.providerID && instanceID == descriptor.instanceID
    }
}

/// 挂在文件树节点上的轨道身份。
struct SourceTrackMount: Hashable, Sendable, Codable {
    let rawTrackKey: String

    static func == (lhs: Self, rhs: Self) -> Bool {
        ExternalSourceIdentity.keyComponent(lhs.rawTrackKey) == ExternalSourceIdentity.keyComponent(rhs.rawTrackKey)
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(ExternalSourceIdentity.keyComponent(rawTrackKey))
    }
}

// MARK: - 媒体解析结果

enum ExternalMediaKind: Sendable, Hashable, Codable {
    case progressiveAudio
    case progressiveVideo
    case hls
    case file
}

/// 一次播放所需的媒体描述；`expiresAt` 非空表示地址会过期，不能跨会话复用。
struct ResolvedExternalMedia: Sendable, Equatable {
    let url: URL
    let headers: [String: String]
    let userAgent: String
    let kind: ExternalMediaKind
    let supportsByteRangeCache: Bool
    let supportsAudioEffects: Bool
    let expiresAt: Date?
}

/// 来源只给页数时不推造作品总数；真实页长与响应一起传递。
enum ExternalSourcePagination: Sendable, Equatable {
    case itemCount(Int)
    /// 可重设源请求页长、但结果会合并为作品时，保留页数而不冒充作品总数。
    case pageCount(Int, allowsPageSizeSelection: Bool = false)

    var totalCount: Int? {
        if case .itemCount(let count) = self { return count }
        return nil
    }

    var isValid: Bool {
        switch self {
        case .itemCount(let count), .pageCount(let count, _): return count >= 0
        }
    }

    var allowsPageSizeSelection: Bool {
        switch self {
        case .itemCount: return true
        case .pageCount(_, let allowed): return allowed
        }
    }

    func totalPages(pageSize: Int) -> Int {
        switch self {
        case .itemCount(let count): return Pagination.pageCount(totalCount: count, pageSize: pageSize)
        case .pageCount(let count, _): return max(1, count)
        }
    }
}

/// 页数和条数由同一个分页值表达，不能互相覆盖或用本页条数伪造总数。
struct ExternalSourcePage<T: Sendable & Equatable>: Sendable, Equatable {
    let items: [T]
    let page: Int
    let pageSize: Int
    let pagination: ExternalSourcePagination
    var totalCount: Int? { pagination.totalCount }
    var totalPages: Int { pagination.totalPages(pageSize: pageSize) }
    /// 当前目录自身的可播放内容，与分页的真实子目录分开呈现。
    let currentDirectoryWork: T?

    init(items: [T], page: Int, pageSize: Int, totalCount: Int,
         currentDirectoryWork: T? = nil) {
        self.items = items
        self.page = page
        self.pageSize = pageSize
        self.pagination = .itemCount(totalCount)
        self.currentDirectoryWork = currentDirectoryWork
    }

    init(items: [T], page: Int, pageSize: Int, totalPages: Int,
         allowsPageSizeSelection: Bool = false,
         currentDirectoryWork: T? = nil) {
        self.items = items
        self.page = page
        self.pageSize = pageSize
        self.pagination = .pageCount(totalPages, allowsPageSizeSelection: allowsPageSizeSelection)
        self.currentDirectoryWork = currentDirectoryWork
    }
}

// MARK: - 错误

enum ExternalSourceAccessRequirement: Equatable, Sendable {
    case membership
    case permission
}

enum ExternalSourceError: Error, Equatable, LocalizedError {
    case providerUnavailable
    case blockedByProtection
    case browserVerificationRequired(sourcePageURL: URL)
    case accessRestricted(requirement: ExternalSourceAccessRequirement, sourcePageURL: URL)
    case workNotFound
    case mediaNotFound
    case signedURLExpired
    case invalidResponse
    case malformedResponse(endpoint: String, field: String)
    case unsupportedMedia
    case unsupportedFilter
    case rateLimited(retryAfterSeconds: Int?)
    case identityAllocationFailed
    /// 服务端以业务信封返回的应用级错误（如 AList 的 `code != 200`），不属于网络故障。
    case remoteApplicationError(code: Int, message: String)

    /// 无参错误返回中文键名供展示方 `.neiroLocalized` 查表（并对齐 `AListSourceProviderTests` 断言）。
    /// 带插值整句必须在此通过 `NeiroLocalization.string(...)` 按 `%@`/`%lld` 格式化返回。
    var errorDescription: String? {
        switch self {
        case .providerUnavailable: return "外部音源暂时不可用"
        case .blockedByProtection: return "外部音源临时不可用或已开启防护"
        case .browserVerificationRequired: return "源站要求浏览器验证，请完成验证后重试"
        case .accessRestricted(let requirement, _):
            return requirement == .membership
                ? "此内容需要源站会员权限，无法在此浏览。请打开原网页查看。"
                : "源站限制了此内容的访问，无法在此浏览。请打开原网页查看。"
        case .workNotFound: return "外部音源上没有这个作品"
        case .mediaNotFound: return "外部音源上找不到可播放的音频"
        case .signedURLExpired: return "外部音源地址已过期，请重试"
        case .invalidResponse: return "外部音源返回了无法解析的内容"
        case .malformedResponse(let endpoint, let field):
            return String(format: NeiroLocalization.string("外部音源响应格式异常（%@：%@）"), endpoint, field)
        case .unsupportedMedia: return "外部音源的媒体格式暂不支持"
        case .unsupportedFilter: return "此外部音源不支持所选筛选条件"
        case .rateLimited(let retryAfterSeconds):
            if let seconds = retryAfterSeconds, seconds > 0 {
                return String(format: NeiroLocalization.string("请求过于频繁，请约 %lld 秒后重试"), Int64(seconds))
            }
            return "请求过于频繁，请稍后重试"
        case .identityAllocationFailed: return "外部音源身份注册失败"
        case .remoteApplicationError(let code, let message):
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            if code == 451 {
                return "当前地区受限（451）"
            }
            guard !trimmed.isEmpty, Self.isDisplayableRemoteMessage(trimmed) else {
                return String(format: NeiroLocalization.string("外部音源返回错误（%lld）"), code)
            }
            return trimmed
        }
    }

    /// 过滤服务端原始报错中的跨语言泄漏（如中文界面下的日文假名或纯英文异常）与 HTML 片段。
    private static func isDisplayableRemoteMessage(_ text: String) -> Bool {
        if text.contains("<") && text.contains(">") { return false }
        let identifier = NeiroLocalization.currentIdentifier
        let hasKana = text.unicodeScalars.contains { scalar in
            (0x3040...0x30FF).contains(scalar.value)
                || (0x31F0...0x31FF).contains(scalar.value)
                || (0xFF65...0xFF9F).contains(scalar.value)
        }
        if hasKana && identifier != "ja" { return false }
        if identifier.hasPrefix("zh") {
            let hasHan = text.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
            if !hasHan { return false }
        }
        return true
    }
}

// MARK: - Provider 协议

/// 外部音源适配器：提供搜索、浏览、详情、文件树与媒体解析。
/// 实现必须保持只读，不得调用任何账户或站点写入接口。
protocol ExternalSourceProvider: Sendable {
    var descriptor: ExternalSourceDescriptor { get }
    /// 列表不带详情元数据的来源，在首屏显示后按需补齐；不改变持久化能力模型。
    var requiresListMetadataEnrichment: Bool { get }
    /// 来源是否提供 `enrichWorks` 批量丰富接口；为 false 时视图模型逐项并发调用 `fetchWork`。
    var supportsBatchMetadataEnrichment: Bool { get }
    func list(_ request: ExternalSourceListRequest) async throws -> ExternalSourcePage<Work>
    func fetchCategories() async throws -> [SourceEntityRef]
    func search(keyword: String, page: Int, pageSize: Int) async throws -> ExternalSourcePage<Work>
    func fetchWork(ref: SourceWorkRef) async throws -> Work
    func fetchTracks(ref: SourceWorkRef) async throws -> [TrackNode]
    /// 取指定目录下的轨道树；目录型来源用于按需展开子目录，其他来源退回整棵作品树。
    func fetchTracks(inDirectory rawWorkKey: String, ref: SourceWorkRef) async throws -> [TrackNode]
    func resolveMedia(track: SourceTrackRef) async throws -> ResolvedExternalMedia
    /// 无关键字时的默认列表；目录型来源返回根目录条目，检索型来源返回最新条目。
    /// 默认不支持，来源按自身能力实现。
    func browse(page: Int, pageSize: Int) async throws -> ExternalSourcePage<Work>
    /// 在指定目录下列出内容；非目录型来源退回根列表。
    func browse(inDirectory rawWorkKey: String, page: Int, pageSize: Int) async throws -> ExternalSourcePage<Work>
    /// 目录型来源的子目录作品；检索型来源返回空数组。
    func fetchChildWorks(ref: SourceWorkRef) async throws -> [Work]
    /// 显式刷新时丢弃当前来源的目录缓存；普通导航仍可复用已加载目录。
    func invalidateDirectoryCache() async
    /// 列表批量元数据补全；默认按需逐项调用 `fetchWork`，支持批量的来源可重写以减少请求次数。
    func enrichWorks(_ works: [Work]) async -> [Work]
    /// 列表首屏前仅用单次批量数值接口（最多 100 条/批）预补全价格、销量、评分等字段，保留逐卡标签按需再补全。
    func enrichCatalogBatchMetrics(_ works: [Work]) async -> [Work]
    /// 详情页音轨文件大小与时长按需异步探测补全；默认原样返回。
    func enrichTracks(_ tracks: [TrackNode], ref: SourceWorkRef) async -> [TrackNode]
    /// 详情页从音轨文件本身提取出的内嵌章节（如 ID3v2 CHAP）；默认返回空。
    func embeddedAudioChapters(for ref: SourceWorkRef) async -> [ExternalAudioChapter]
}

extension ExternalSourceProvider {
    var requiresListMetadataEnrichment: Bool { false }
    var supportsBatchMetadataEnrichment: Bool { false }

    func fetchCategories() async throws -> [SourceEntityRef] { [] }

    func enrichWorks(_ works: [Work]) async -> [Work] { works }

    func enrichCatalogBatchMetrics(_ works: [Work]) async -> [Work] { works }

    func enrichTracks(_ tracks: [TrackNode], ref: SourceWorkRef) async -> [TrackNode] { tracks }

    func embeddedAudioChapters(for ref: SourceWorkRef) async -> [ExternalAudioChapter] { [] }

    func list(_ request: ExternalSourceListRequest) async throws -> ExternalSourcePage<Work> {
        guard request.category == nil, request.entity == nil, request.sortOrder == .latest else {
            throw ExternalSourceError.unsupportedFilter
        }
        guard request.page > 0, request.pageSize > 0 else { throw ExternalSourceError.invalidResponse }
        if !request.keyword.isEmpty {
            return try await search(keyword: request.keyword, page: request.page, pageSize: request.pageSize)
        }
        if let directory = request.directory {
            return try await browse(inDirectory: directory, page: request.page, pageSize: request.pageSize)
        }
        return try await browse(page: request.page, pageSize: request.pageSize)
    }

    func browse(page: Int, pageSize: Int) async throws -> ExternalSourcePage<Work> {
        ExternalSourcePage(items: [], page: max(page, 1), pageSize: max(pageSize, 1), totalCount: 0)
    }

    func browse(inDirectory rawWorkKey: String, page: Int, pageSize: Int) async throws -> ExternalSourcePage<Work> {
        try await browse(page: page, pageSize: pageSize)
    }

    func fetchChildWorks(ref: SourceWorkRef) async throws -> [Work] {
        []
    }

    func fetchTracks(inDirectory rawWorkKey: String, ref: SourceWorkRef) async throws -> [TrackNode] {
        try await fetchTracks(ref: ref)
    }

    func invalidateDirectoryCache() async {}
}

// MARK: - RJ 规范化

/// 音声番号的格式判定与规范化，供 WP 类站点的 slug 查询与展示复用。
enum ExternalRJPattern {
    /// 形如 `RJ` + 6~8 位数字（大小写不敏感）。
    static func matches(_ raw: String) -> Bool {
        normalized(raw) != nil
    }

    /// 规范化为大写 `RJ` + 6~8 位数字（不补零）；不匹配时返回 nil。
    static func normalized(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard trimmed.count >= 8, trimmed.count <= 10, trimmed.hasPrefix("RJ") else { return nil }
        let digits = trimmed.dropFirst(2)
        guard digits.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return trimmed
    }

    /// 规范化 DLsite 目录编号：支持 `RJ` / `VJ` / `BJ` + 6~8 位数字（不补零）。
    static func normalizedCatalogCode(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard trimmed.count >= 8, trimmed.count <= 10 else { return nil }
        let prefix = trimmed.prefix(2)
        guard prefix == "RJ" || prefix == "VJ" || prefix == "BJ" else { return nil }
        let digits = trimmed.dropFirst(2)
        guard digits.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return trimmed
    }

    /// WordPress 站点的 slug 形式：小写 `rj` + 数字，如 `rj01728828`。
    static func slug(from raw: String) -> String? {
        normalized(raw)?.lowercased()
    }

    /// 从任意文本中提取首个番号，用于 AList 目录名之类的自由文本。
    static func firstMatch(in text: String) -> String? {
        let upper = text.uppercased()
        guard let range = upper.range(of: #"RJ\d{6,8}"#, options: .regularExpression) else { return nil }
        return String(upper[range])
    }
}

// MARK: - 本地 ID 分配

/// 会话内临时 ID 分配器：仅保证单次运行内唯一，不落地持久化。
/// 稳定身份由 `SourceMountIdentity` 承担，不从整数 ID 反推。
@MainActor
final class ExternalWorkIDAllocator {
    private var nextID: Int
    private var assigned: [String: Int] = [:]

    /// 号段起点，避开 asmr.one 的整数 ID 空间（实测其 ID 量级为 6 位）。
    static let firstID = 1_000_000_000

    init(firstID: Int = ExternalWorkIDAllocator.firstID) {
        self.nextID = firstID
    }

    /// 同一身份重复请求返回同一 ID；新身份按分配顺序递增。
    /// 溢出时返回 nil，由调用方转为 `identityAllocationFailed`，不跨段回绕。
    func localID(for identityKey: String) -> Int? {
        if let existing = assigned[identityKey] { return existing }
        guard nextID < Int.max else { return nil }
        let id = nextID
        nextID += 1
        assigned[identityKey] = id
        return id
    }

    /// 当前会话已分配数量，供诊断与测试使用。
    var assignedCount: Int { assigned.count }
}
