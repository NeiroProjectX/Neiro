import Foundation

/// 统一列表与详情接口的作品数据，兼容扁平社团字段和嵌套标签。
struct Work: Codable, Identifiable, Equatable, Hashable, Sendable {
    let id: Int
    let title: String

    /// 列表可能只给扁平社团字段，详情可提供完整 Circle。
    let circleId: Int?
    let circleName: String?        // API 字段名 `name`
    let circle: Circle?

    let vas: [Va]?

    let tags: TagContainer?

    /// 年龄分级原文；解码优先使用 age，缺省时读取 age_category_string。
    let age: String?
    let release: String?

    let dlCount: Int?
    let price: Int?
    let reviewCount: Int?
    let rateCount: Int?
    let rateAverage2dp: Double?
    let hasSubtitle: Bool?
    let duration: Int?             // 秒

    /// 用户进度原始值：marked / listening / listened / replay / postponed。
    let progress: String?
    let userRating: Int?           // 1-5 星
    /// 更新进度时须原样带回评语，避免覆盖用户文本。
    let reviewText: String?
    /// 用户 Review 最后更新时间，格式为 ISO 日期字符串。
    let updatedAt: String?

    let rateCountDetail: [RatingDetail]?
    let images: [String]?
    let description: String?

    /// 真实番号，如 RJ01657200
    let sourceId: String?
    /// 作品来源类型（source_type，如 dlsite/other），供 canonical 路由构造。
    let sourceType: String?
    let sourceUrl: String?

    let originalWorkno: String?
    let translationInfo: WorkTranslationMetadata?
    let languageEditions: [WorkLanguageEdition]?
    let otherLanguageEditions: [TranslationInfo]?

    /// 外部音源挂载身份；asmr.one 响应没有该字段，解码为 nil。
    let sourceMount: SourceMountIdentity?

    /// 目录型来源的容器目录标记，只用于界面决定「下钻」还是「打开详情」。
    /// 不参与编解码：它是会话内的临时判断，不是作品数据。
    var isSourceDirectory: Bool = false

    /// 外部来源的增强元数据（价格、评分、销量、社团等）。
    /// 只在打开详情时按来源能力尽力补齐，缺失即为 nil，界面不显示对应区域。
    var externalMetadata: ExternalWorkMetadata?

    enum CodingKeys: String, CodingKey {
        case id, title, vas, tags, age, release, price, duration, progress, description, images
        case circleId = "circle_id"
        case circleName = "name"
        case circle
        case dlCount = "dl_count"
        case reviewCount = "review_count"
        case rateCount = "rate_count"
        case rateAverage2dp = "rate_average_2dp"
        case hasSubtitle = "has_subtitle"
        case userRating = "userRating"
        case reviewText = "review_text"
        case updatedAt = "updated_at"
        case rateCountDetail = "rate_count_detail"
        case sourceId = "source_id"
        case sourceType = "source_type"
        case sourceUrl = "source_url"
        case originalWorkno = "original_workno"
        case translationInfo = "translation_info"
        case languageEditions = "language_editions"
        case otherLanguageEditions = "other_language_editions_in_db"
        case sourceMount
    }

    /// 外源作品的显式构造入口：外站数据不经 JSON 解码，字段只覆盖实际可得的部分。
    /// 时长接受秒级浮点并按解码路径一致的方式取整，非法值抛错而不是静默丢弃。
    init(id: Int,
         title: String,
         sourceId: String? = nil,
         sourceType: String? = nil,
         sourceUrl: String? = nil,
         duration: Double? = nil,
         originalWorkno: String? = nil,
         translationInfo: WorkTranslationMetadata? = nil,
         languageEditions: [WorkLanguageEdition]? = nil,
         otherLanguageEditions: [TranslationInfo]? = nil,
         circleName: String? = nil,
         progress: String? = nil,
         sourceMount: SourceMountIdentity? = nil) throws {
        let validatedDuration = try Self.validateDuration(duration)
        self.id = id
        self.title = title
        self.circleId = nil
        self.circleName = circleName
        self.circle = nil
        self.vas = nil
        self.tags = nil
        self.age = nil
        self.release = nil
        self.dlCount = nil
        self.price = nil
        self.reviewCount = nil
        self.rateCount = nil
        self.rateAverage2dp = nil
        self.hasSubtitle = nil
        self.duration = validatedDuration.map { Int($0.rounded(.towardZero)) }
        self.progress = progress
        self.userRating = nil
        self.reviewText = nil
        self.updatedAt = nil
        self.rateCountDetail = nil
        self.images = nil
        self.description = nil
        self.sourceId = sourceId
        self.sourceType = sourceType
        self.sourceUrl = sourceUrl
        self.originalWorkno = originalWorkno
        self.translationInfo = translationInfo
        self.languageEditions = languageEditions
        self.otherLanguageEditions = otherLanguageEditions
        self.sourceMount = sourceMount
    }

    /// 本地导入作品显式构造入口：支持无编号「本地作品」与绑定 RJ 号后从 DLsite 补全的完整元数据。
    static func localImported(
        id: Int,
        title: String,
        sourceId: String?,
        circleName: String?,
        voiceActors: [String],
        tagNames: [String],
        age: String?,
        releaseDate: String?,
        price: Int?,
        rateAverage: Double?,
        rateCount: Int?,
        reviewCount: Int? = nil,
        dlCount: Int?,
        duration: Int?,
        hasSubtitle: Bool,
        externalMetadata: ExternalWorkMetadata? = nil
    ) -> Work {
        let vaModels: [Va]? = voiceActors.isEmpty ? nil : voiceActors.enumerated().map { idx, name in
            Va(id: "local-va-\(idx)-\(name)", name: name)
        }
        let tagModels: [Tag]? = tagNames.isEmpty ? nil : tagNames.enumerated().map { idx, name in
            Tag(id: 9_000_000 + idx, name: name)
        }
        return Work(
            localID: id,
            title: title,
            sourceId: sourceId,
            circleName: circleName,
            vas: vaModels,
            tags: tagModels,
            age: age,
            releaseDate: releaseDate,
            price: price,
            rateAverage: rateAverage,
            rateCount: rateCount,
            reviewCount: reviewCount,
            dlCount: dlCount,
            duration: duration,
            hasSubtitle: hasSubtitle,
            externalMetadata: externalMetadata
        )
    }

    private init(
        localID: Int,
        title: String,
        sourceId: String?,
        circleName: String?,
        vas: [Va]?,
        tags: [Tag]?,
        age: String?,
        releaseDate: String?,
        price: Int?,
        rateAverage: Double?,
        rateCount: Int?,
        reviewCount: Int?,
        dlCount: Int?,
        duration: Int?,
        hasSubtitle: Bool,
        externalMetadata: ExternalWorkMetadata?
    ) {
        self.id = localID
        self.title = title
        self.circleId = nil
        self.circleName = circleName
        self.circle = nil
        self.vas = vas
        self.tags = tags.map { TagContainer(tags: $0) }
        self.age = age
        self.release = releaseDate
        self.dlCount = dlCount
        self.price = price
        self.reviewCount = reviewCount
        self.rateCount = rateCount
        self.rateAverage2dp = rateAverage
        self.hasSubtitle = hasSubtitle
        self.duration = duration
        self.progress = nil
        self.userRating = nil
        self.reviewText = nil
        self.updatedAt = nil
        self.rateCountDetail = nil
        self.images = nil
        self.description = nil
        self.sourceId = sourceId
        self.sourceType = LocalAudioSource.sourceType
        self.sourceUrl = nil
        self.originalWorkno = nil
        self.translationInfo = nil
        self.languageEditions = nil
        self.otherLanguageEditions = nil
        self.sourceMount = nil
        self.externalMetadata = externalMetadata
    }

    /// 供跳转详情页使用的即时骨架占位模型，后续由详情并发请求无缝覆写完整字段。
    static func seedPlaceholder(
        id: Int,
        title: String = "",
        sourceId: String? = nil,
        circleId: Int? = nil,
        circleName: String? = nil,
        vas: [Va]? = nil,
        tags: [Tag]? = nil
    ) -> Work {
        Work(
            seedID: id,
            title: title,
            sourceId: sourceId,
            circleId: circleId,
            circleName: circleName,
            vas: vas,
            tags: tags
        )
    }

    private init(
        seedID: Int,
        title: String,
        sourceId: String?,
        circleId: Int?,
        circleName: String?,
        vas: [Va]?,
        tags: [Tag]?
    ) {
        self.id = seedID
        self.title = title
        self.circleId = circleId
        self.circleName = circleName
        self.circle = circleId.flatMap { cid in circleName.map { Circle(id: cid, title: $0) } }
        self.vas = vas
        self.tags = tags.map { TagContainer(tags: $0) }
        self.age = nil
        self.release = nil
        self.dlCount = nil
        self.price = nil
        self.reviewCount = nil
        self.rateCount = nil
        self.rateAverage2dp = nil
        self.hasSubtitle = nil
        self.duration = nil
        self.progress = nil
        self.userRating = nil
        self.reviewText = nil
        self.updatedAt = nil
        self.rateCountDetail = nil
        self.images = nil
        self.description = nil
        self.sourceId = sourceId
        self.sourceType = nil
        self.sourceUrl = nil
        self.originalWorkno = nil
        self.translationInfo = nil
        self.languageEditions = nil
        self.otherLanguageEditions = nil
        self.sourceMount = nil
    }

    /// 与 `APINumericBounds` 相同的接受范围：有限且落在 0...Int.max 内，否则抛错。
    private static func validateDuration(_ raw: Double?) throws -> Double? {
        guard let raw else { return nil }
        guard raw.isFinite, (0...APINumericBounds.maximumSeconds).contains(raw) else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: [],
                debugDescription: "Numeric value outside supported range"))
        }
        return raw
    }

    /// 返回替换本地 ID 的副本，供外部音源分配会话内标识。
    func withLocalID(_ localID: Int) -> Work {
        Work(copying: self, id: localID)
    }

    /// 按选中的外源内容语言视图生成展示副本，不改动本地 ID 与播放挂载身份。
    func applyingExternalVariant(_ variant: ExternalLocalizedVariant) -> Work {
        let baseMeta = externalMetadata ?? ExternalWorkMetadata()
        let nextTitle = variant.title.isEmpty ? title : variant.title
        let nextCircle = variant.circleName ?? baseMeta.circleName ?? circleName
        let nextGenres = variant.genres.isEmpty ? baseMeta.genres : variant.genres
        let nextChapters = variant.audioChapters.isEmpty ? baseMeta.audioChapters : variant.audioChapters
        let nextVAs = variant.voiceActors.isEmpty ? baseMeta.voiceActors : variant.voiceActors
        let updatedMeta = ExternalWorkMetadata(
            price: baseMeta.price,
            officialPrice: baseMeta.officialPrice,
            isOnSale: baseMeta.isOnSale,
            discountRate: baseMeta.discountRate,
            rating: baseMeta.rating,
            ratingCount: baseMeta.ratingCount,
            reviewCount: baseMeta.reviewCount,
            salesCount: baseMeta.salesCount,
            releaseDate: baseMeta.releaseDate,
            publishedDate: baseMeta.publishedDate,
            updatedDate: baseMeta.updatedDate,
            sourceModifiedAt: baseMeta.sourceModifiedAt,
            genres: nextGenres,
            audioChapters: nextChapters,
            categories: baseMeta.categories,
            creators: baseMeta.creators,
            circleName: nextCircle,
            voiceActors: nextVAs,
            ageRating: baseMeta.ageRating,
            totalDurationSeconds: baseMeta.totalDurationSeconds,
            hasCatalogEnrichment: baseMeta.hasCatalogEnrichment,
            localizedVariants: baseMeta.localizedVariants
        )
        return Work(copying: self, title: nextTitle, circleName: nextCircle, externalMetadata: updatedMeta)
    }

    /// 逐字段复制的内部构造路径，避免重复书写全部默认值。
    private init(copying other: Work,
                 id: Int? = nil,
                 title: String? = nil,
                 circleName: String? = nil,
                 externalMetadata: ExternalWorkMetadata? = nil) {
        self.id = id ?? other.id
        self.title = title ?? other.title
        self.circleId = other.circleId
        self.circleName = circleName ?? other.circleName
        self.circle = other.circle
        self.vas = other.vas
        self.tags = other.tags
        self.age = other.age
        self.release = other.release
        self.dlCount = other.dlCount
        self.price = other.price
        self.reviewCount = other.reviewCount
        self.rateCount = other.rateCount
        self.rateAverage2dp = other.rateAverage2dp
        self.hasSubtitle = other.hasSubtitle
        self.duration = other.duration
        self.progress = other.progress
        self.userRating = other.userRating
        self.reviewText = other.reviewText
        self.updatedAt = other.updatedAt
        self.rateCountDetail = other.rateCountDetail
        self.images = other.images
        self.description = other.description
        self.sourceId = other.sourceId
        self.sourceType = other.sourceType
        self.sourceUrl = other.sourceUrl
        self.originalWorkno = other.originalWorkno
        self.translationInfo = other.translationInfo
        self.languageEditions = other.languageEditions
        self.otherLanguageEditions = other.otherLanguageEditions
        self.sourceMount = other.sourceMount
        self.isSourceDirectory = other.isSourceDirectory
        self.externalMetadata = externalMetadata ?? other.externalMetadata
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)

        id = try c.decode(Int.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)

        // 非核心文本与社团字段允许缺省；数值边界和评分明细仍执行严格校验。
        circleId = try? c.decodeIfPresent(Int.self, forKey: .circleId)
        circleName = try? c.decodeIfPresent(String.self, forKey: .circleName)
        circle = try? c.decodeIfPresent(Circle.self, forKey: .circle)
        vas = try? c.decodeIfPresent([Va].self, forKey: .vas)

        if let container: TagContainer = try? c.decode(TagContainer.self, forKey: .tags) {
            tags = container
        } else if let directTags: [Tag] = try? c.decode([Tag].self, forKey: .tags) {
            tags = TagContainer(tags: directTags)
        } else {
            tags = nil
        }

        release = try? c.decodeIfPresent(String.self, forKey: .release)
        dlCount = try? c.decodeIfPresent(Int.self, forKey: .dlCount)
        price = try? c.decodeIfPresent(Int.self, forKey: .price)
        reviewCount = try? c.decodeIfPresent(Int.self, forKey: .reviewCount)
        rateCount = try? c.decodeIfPresent(Int.self, forKey: .rateCount)
        rateAverage2dp = try APINumericBounds.optionalNumber(in: c, forKey: .rateAverage2dp, range: 0...5)
        hasSubtitle = try? c.decodeIfPresent(Bool.self, forKey: .hasSubtitle)

        duration = try APINumericBounds.optionalNumber(in: c, forKey: .duration)
            .map { Int($0.rounded(.towardZero)) }

        progress = try? c.decodeIfPresent(String.self, forKey: .progress)
        userRating = try? c.decodeIfPresent(Int.self, forKey: .userRating)
        reviewText = try? c.decodeIfPresent(String.self, forKey: .reviewText)
        updatedAt = try? c.decodeIfPresent(String.self, forKey: .updatedAt)
        rateCountDetail = try c.decodeIfPresent([RatingDetail].self, forKey: .rateCountDetail)
        images = try? c.decodeIfPresent([String].self, forKey: .images)
        description = try? c.decodeIfPresent(String.self, forKey: .description)
        sourceId = try? c.decodeIfPresent(String.self, forKey: .sourceId)
        sourceType = try? c.decodeIfPresent(String.self, forKey: .sourceType)
        sourceUrl = try? c.decodeIfPresent(String.self, forKey: .sourceUrl)
        originalWorkno = try? c.decodeIfPresent(String.self, forKey: .originalWorkno)
        translationInfo = try? c.decodeIfPresent(WorkTranslationMetadata.self, forKey: .translationInfo)
        languageEditions = try? c.decodeIfPresent([WorkLanguageEdition].self, forKey: .languageEditions)
        otherLanguageEditions = try? c.decodeIfPresent([TranslationInfo].self, forKey: .otherLanguageEditions)
        // asmr.one 响应不含该字段，缺失即为 nil。
        sourceMount = try? c.decodeIfPresent(SourceMountIdentity.self, forKey: .sourceMount)

        let ageDirect: String? = try? c.decodeIfPresent(String.self, forKey: .age)
        if let s = ageDirect, !s.isEmpty {
            age = s
        } else {
            age = try? decoder.container(keyedBy: ExtraKeys.self)
                .decodeIfPresent(String.self, forKey: .ageCategoryString)
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(title, forKey: .title)
        try c.encodeIfPresent(circleId, forKey: .circleId)
        try c.encodeIfPresent(circleName, forKey: .circleName)
        try c.encodeIfPresent(circle, forKey: .circle)
        try c.encodeIfPresent(vas, forKey: .vas)
        try c.encodeIfPresent(tags, forKey: .tags)
        try c.encodeIfPresent(age, forKey: .age)
        try c.encodeIfPresent(release, forKey: .release)
        try c.encodeIfPresent(dlCount, forKey: .dlCount)
        try c.encodeIfPresent(price, forKey: .price)
        try c.encodeIfPresent(reviewCount, forKey: .reviewCount)
        try c.encodeIfPresent(rateCount, forKey: .rateCount)
        try c.encodeIfPresent(rateAverage2dp, forKey: .rateAverage2dp)
        try c.encodeIfPresent(hasSubtitle, forKey: .hasSubtitle)
        try c.encodeIfPresent(duration, forKey: .duration)
        try c.encodeIfPresent(progress, forKey: .progress)
        try c.encodeIfPresent(userRating, forKey: .userRating)
        try c.encodeIfPresent(reviewText, forKey: .reviewText)
        try c.encodeIfPresent(updatedAt, forKey: .updatedAt)
        try c.encodeIfPresent(rateCountDetail, forKey: .rateCountDetail)
        try c.encodeIfPresent(images, forKey: .images)
        try c.encodeIfPresent(description, forKey: .description)
        try c.encodeIfPresent(sourceId, forKey: .sourceId)
        try c.encodeIfPresent(sourceType, forKey: .sourceType)
        try c.encodeIfPresent(sourceUrl, forKey: .sourceUrl)
        try c.encodeIfPresent(originalWorkno, forKey: .originalWorkno)
        try c.encodeIfPresent(translationInfo, forKey: .translationInfo)
        try c.encodeIfPresent(languageEditions, forKey: .languageEditions)
        try c.encodeIfPresent(otherLanguageEditions, forKey: .otherLanguageEditions)
        try c.encodeIfPresent(sourceMount, forKey: .sourceMount)
    }

    // MARK: - 便捷派生属性

    /// 提取当前作品自身的主站语言标记（优先 `translation_info.lang`，缺省时按番号匹配 `language_editions`）。
    var resolvedLanguageCode: String {
        if let direct = translationInfo?.lang.trimmingCharacters(in: .whitespacesAndNewlines), !direct.isEmpty {
            return direct
        }
        if let editions = languageEditions, let source = sourceId?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(), !source.isEmpty {
            if let matched = editions.first(where: { $0.workno.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() == source }) {
                let lang = matched.lang.trimmingCharacters(in: .whitespacesAndNewlines)
                if !lang.isEmpty { return lang }
                let label = matched.label.trimmingCharacters(in: .whitespacesAndNewlines)
                if !label.isEmpty { return label }
            }
        }
        return ""
    }

    /// 归一化后的原作编号，供无直连多译本关联使用。
    var resolvedOriginalWorkno: String? {
        for raw in [originalWorkno, translationInfo?.originalWorkno, translationInfo?.parentWorkno] {
            guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
                  !trimmed.isEmpty else {
                continue
            }
            return trimmed
        }
        return nil
    }

    var circleTitle: String { circle?.title ?? circleName ?? "" }

    /// 外源作品优先提取已丰富后的社团名（兼容主字段与 `externalMetadata`），无值返回 nil。
    var resolvedExternalCircleName: String? {
        let primary = circleTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !primary.isEmpty { return primary }
        if let metaCircle = externalMetadata?.circleName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !metaCircle.isEmpty {
            return metaCircle
        }
        let creatorCircle = externalMetadata?.creators
            .first(where: { $0.taxonomy == .circle })?
            .name.trimmingCharacters(in: .whitespacesAndNewlines)
        return creatorCircle?.isEmpty == false ? creatorCircle : nil
    }

    /// 外源作品优先提取已清洗去重的声优列表（兼容 `vas`、`externalMetadata.voiceActors` 与 `creators`）。
    var resolvedExternalVoiceActors: [String] {
        let fromVAs = AudioTrack.normalizedVoiceActorNames(vas?.map(\.name))
        if !fromVAs.isEmpty {
            return fromVAs
        }
        if let metaVAs = externalMetadata?.voiceActors {
            let normalized = AudioTrack.normalizedVoiceActorNames(metaVAs)
            if !normalized.isEmpty { return normalized }
        }
        let creatorVAs = externalMetadata?.creators
            .filter { $0.taxonomy == .cv }
            .map(\.name)
        return AudioTrack.normalizedVoiceActorNames(creatorVAs)
    }

    var isLocalImported: Bool {
        sourceType == LocalAudioSource.sourceType
    }

    /// 校验番号是否为标准 DLsite 格式（RJ / VJ / BJ + 6~8 位数字），拒绝内部 ID 或自定义代号冒充。
    static func isRealCatalogCode(_ raw: String?) -> Bool {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return false }
        return trimmed.range(of: #"^(?:RJ|VJ|BJ)\d{6,8}$"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// 匹配标准 DMM 同人编号（`D_` + 5~8 位数字，不区分大小写）并返回规范化大写形式。
    static func normalizedDMMDoujinCode(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              trimmed.range(of: #"^(?:D|d)_\d{5,8}$"#, options: .regularExpression) != nil else {
            return nil
        }
        return "D_" + trimmed.dropFirst(2)
    }

    /// 构造 DMM 同人作品页面地址；非标准 `D_` 编号不拼接无效链接。
    static func dmmDoujinURL(for raw: String?) -> URL? {
        guard let code = normalizedDMMDoujinCode(raw) else { return nil }
        return URL(string: "https://www.dmm.co.jp/dc/doujin/-/detail/=/cid=\(code.lowercased())/")
    }

    /// 匹配常见商业编号形态（2~5 位大写字母-4~7 位数字）；因易与自建或目录流水前缀碰撞，必须联合元数据信号判定。
    static func isCommercialCatalogCodePattern(_ raw: String?) -> Bool {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
              !trimmed.isEmpty else { return false }
        return trimmed.range(of: #"^[A-Z]{2,5}-\d{4,7}$"#, options: .regularExpression) != nil
    }

    /// 匹配通用编目代号形态（2~32 位字母/数字/连字符/下划线/点，排除路径分隔符、空白与音视频文件名），仅结合元数据联合放行。
    static func isGenericCatalogCodePattern(_ raw: String?) -> Bool {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              trimmed.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]{1,31}$"#, options: .regularExpression) != nil else {
            return false
        }
        let lower = trimmed.lowercased()
        let mediaExtensions = [".mp3", ".wav", ".flac", ".m4a", ".aac", ".ogg", ".opus", ".wma",
                               ".mp4", ".mov", ".m4v", ".mkv", ".webm", ".avi", ".flv", ".lrc", ".vtt", ".srt"]
        return !mediaExtensions.contains { lower.hasSuffix($0) }
    }

    /// 判断作品是否携带真实可信的编目元数据，用于通用区分正式作品与无元数据文件树项。
    var hasStructuredCatalogMetadata: Bool {
        if !circleTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        if let vas, !vas.isEmpty { return true }
        if !visibleTags.isEmpty { return true }
        if let release, !release.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        if let sourceUrl,
           let url = URL(string: sourceUrl.trimmingCharacters(in: .whitespacesAndNewlines)),
           let scheme = url.scheme?.lowercased(),
           scheme == "http" || scheme == "https" {
            return true
        }
        return dlCount != nil
            || price != nil
            || rateAverage2dp != nil
            || (rateCount ?? 0) > 0
            || (reviewCount ?? 0) > 0
    }

    /// 校验正式可编目作品编号：DLsite (`RJ/VJ/BJ`)、DMM 同人 (`D_xxxxx`)，或带真实编目元数据的商业/通用档案馆编号。
    static func isFormalCatalogCode(_ raw: String?, hasStructuredMetadata: Bool = false) -> Bool {
        if isRealCatalogCode(raw) { return true }
        if normalizedDMMDoujinCode(raw) != nil { return true }
        guard hasStructuredMetadata else { return false }
        return isCommercialCatalogCodePattern(raw) || isGenericCatalogCodePattern(raw)
    }

    /// 校验正式可编目作品身份（含经典 6~8 位 integer Kikoeru 主键及带编目元数据条目），用于详情页样式与历史持久化准入。
    static func isFormalCatalogIdentity(workID: Int?, sourceId: String?, hasStructuredMetadata: Bool = false) -> Bool {
        if let trimmed = sourceId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !trimmed.isEmpty {
            return isFormalCatalogCode(trimmed, hasStructuredMetadata: hasStructuredMetadata)
        }
        if isRealCatalogIdentity(workID: workID, sourceId: nil) {
            return true
        }
        return hasStructuredMetadata && (workID ?? 0) > 0
    }

    /// 识别真实 DLsite 作品身份：显式提供 `sourceId` 时严格校验番号格式，省略 `sourceId` 时兼容以 6~8 位 RJ 整数为主键的经典 Kikoeru。
    static func isRealCatalogIdentity(workID: Int?, sourceId: String?) -> Bool {
        if let trimmed = sourceId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !trimmed.isEmpty {
            return isRealCatalogCode(trimmed)
        }
        guard let workID else { return false }
        return (100_000...99_999_999).contains(workID)
    }

    var hasRealRJ: Bool {
        if let trimmed = sourceId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !trimmed.isEmpty {
            return Self.isRealCatalogCode(trimmed)
        }
        if Self.isRealCatalogIdentity(workID: id, sourceId: nil) {
            return true
        }
        guard id > 0 else { return false }
        return dlCount != nil
            || price != nil
            || rateAverage2dp != nil
            || (rateCount ?? 0) > 0
            || (reviewCount ?? 0) > 0
    }

    /// 是否属于可呈现正式作品详情与记录进度的编目作品（兼容 DLsite、DMM 同人与带元数据商业编号）。
    var hasFormalCatalogIdentity: Bool {
        if let trimmed = sourceId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !trimmed.isEmpty {
            return Self.isFormalCatalogCode(trimmed, hasStructuredMetadata: hasStructuredCatalogMetadata)
        }
        if let externalRJ = sourceMount?.catalogRJ?.trimmingCharacters(in: .whitespacesAndNewlines),
           !externalRJ.isEmpty,
           Self.isRealCatalogCode(externalRJ) {
            return true
        }
        if Self.isRealCatalogIdentity(workID: id, sourceId: nil) {
            return true
        }
        return id > 0 && hasStructuredCatalogMetadata
    }

    /// 供复制菜单使用的正式作品编号；DLsite 保持大写的 `RJ/VJ/BJ`，非 DLsite 正式番号保留规范大写形式。
    var copyableCatalogCode: String? {
        guard hasFormalCatalogIdentity else { return nil }
        if let trimmed = sourceId?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
            if let dmm = Self.normalizedDMMDoujinCode(trimmed) { return dmm }
            return trimmed.uppercased()
        }
        if let externalRJ = sourceMount?.catalogRJ?.trimmingCharacters(in: .whitespacesAndNewlines),
           !externalRJ.isEmpty,
           Self.isRealCatalogCode(externalRJ) {
            return externalRJ.uppercased()
        }
        guard hasRealRJ else { return nil }
        return displayId
    }

    /// 复制菜单文案：DLsite 番号沿用「复制 RJ 号」，其余正式编目作品显示「复制编号」。
    var catalogCopyTitleKey: String {
        catalogCodeUsesRJLabel ? "复制 RJ 号" : "复制编号"
    }

    var catalogCopiedToastKey: String {
        catalogCodeUsesRJLabel ? "已复制 RJ 号" : "已复制编号"
    }

    private var catalogCodeUsesRJLabel: Bool {
        if let trimmed = sourceId?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
            return Self.isRealCatalogCode(trimmed)
        }
        if let externalRJ = sourceMount?.catalogRJ?.trimmingCharacters(in: .whitespacesAndNewlines), !externalRJ.isEmpty {
            return Self.isRealCatalogCode(externalRJ)
        }
        return hasRealRJ
    }

    /// 显示用番号：优先 sourceId；本地未绑定作品显示「本地作品」，外部音源显示来源短名，主站由 id 格式化 RJ 码。
    var displayId: String {
        let sid = sourceId?.trimmingCharacters(in: .whitespaces)
        if let sid, !sid.isEmpty { return sid }
        if isLocalImported { return NeiroLocalization.string("本地作品") }
        if let mount = sourceMount {
            return "\(mount.presentedBadge) · \(mount.presentedTitle)"
        }
        return String(format: "RJ%08d", id)
    }

    /// 单源浏览视角下不重复拼接外源站点短名，仅展示原始条目编号或标题。
    func cardDisplayId(hidesSourceBadge: Bool) -> String {
        guard hidesSourceBadge,
              (sourceId?.trimmingCharacters(in: .whitespaces).isEmpty ?? true),
              !isLocalImported,
              let mount = sourceMount else {
            return displayId
        }
        return mount.presentedTitle
    }

    /// 卡片与详情共用标签规则：隐藏反对项，默认标签排在用户标签前，组内保持服务端顺序。
    var visibleTags: [Tag] {
        guard let all = tags?.tags else { return [] }
        let normal = all.filter { $0.visibility == .normal }
        let weak = all.filter { $0.visibility == .weak }
        return normal + weak
    }

    /// 原图封面端点的相对路径；不附加 .jpg，以免切换到压缩版本。
    var mainCoverPath: String { "/api/cover/\(id)?type=main" }
    var samCoverPath: String { "/api/cover/\(id)?type=sam" }
    var thumbnailCoverPath: String { "/api/cover/\(id)?type=240x240" }

    static func == (lhs: Work, rhs: Work) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }

    // MARK: - 社团（嵌套以避免与 SwiftUI.Circle 命名冲突）
    struct Circle: Codable, Equatable, Hashable, Identifiable, Sendable {
        let id: Int
        let title: String        // API 字段名 `name`

        enum CodingKeys: String, CodingKey { case id; case title = "name" }

        init(id: Int, title: String) {
            self.id = id
            self.title = title
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = (try? c.decode(Int.self, forKey: .id)) ?? 0
            title = (try? c.decode(String.self, forKey: .title)) ?? ""
        }
    }
}

// MARK: - 其他模型

struct Va: Codable, Equatable, Hashable, Identifiable, Sendable {
    let id: String
    /// 真实服务端标识；临时 UI 身份不得用于持久化屏蔽或写回缓存。
    let blockingID: String?
    let name: String

    init(id: String, name: String) {
        let cleaned = id.trimmingCharacters(in: .whitespacesAndNewlines)
        self.id = id
        self.blockingID = cleaned.isEmpty ? nil : cleaned
        self.name = name
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rawID = (try? c.decode(String.self, forKey: .id))
            ?? (try? c.decode(Int.self, forKey: .id)).map(String.init)
        let cleanedID = rawID?.trimmingCharacters(in: .whitespacesAndNewlines)
        blockingID = cleanedID.flatMap { $0.isEmpty ? nil : $0 }
        id = rawID ?? UUID().uuidString
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(blockingID, forKey: .id)
        try c.encode(name, forKey: .name)
    }

    enum CodingKeys: String, CodingKey { case id, name }
}

/// 官方服务器标签嵌套结构：`{ "tags": [Tag] }`。
struct TagContainer: Codable, Equatable, Hashable, Sendable {
    let tags: [Tag]?

    init(tags: [Tag]? = nil) { self.tags = tags }
}

struct Tag: Codable, Equatable, Hashable, Identifiable, Sendable {
    let id: Int
    let name: String
    let upvote: Int?
    let downvote: Int?
    /// 我的投票状态：0 未投票 / 1 支持 / 2 反对
    let myVote: Int?
    /// 服务端标签状态：1 默认 / 0 用户添加 / 2 被反对。
    let voteStatus: Int?

    init(id: Int, name: String, upvote: Int? = nil, downvote: Int? = nil, myVote: Int? = nil, voteStatus: Int? = nil) {
        self.id = id
        self.name = name
        self.upvote = upvote
        self.downvote = downvote
        self.myVote = myVote
        self.voteStatus = voteStatus
    }

    enum CodingKeys: String, CodingKey {
        case id, name, upvote, downvote
        case myVote = "myVote"
        case voteStatus = "voteStatus"
    }

    var isUserAdded: Bool { voteStatus == 0 }

    /// 标签展示分级；缺省或未知服务端状态按正常标签显示。
    enum Visibility { case normal, weak, downvoted }
    var visibility: Visibility {
        switch voteStatus {
        case 0:       return .weak
        case 2:       return .downvoted
        default:      return .normal
        }
    }

    var isVisible: Bool { visibility != .downvoted }
}

struct RatingDetail: Codable, Equatable, Hashable, Sendable {
    let reviewPoint: Int
    let count: Int
    let ratio: Int

    enum CodingKeys: String, CodingKey {
        case reviewPoint = "review_point"
        case count, ratio
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        reviewPoint = (try? c.decode(Int.self, forKey: .reviewPoint)) ?? 0
        count = (try? c.decode(Int.self, forKey: .count)) ?? 0
        ratio = try APINumericBounds.optionalNumber(in: c, forKey: .ratio, range: 0...100)
            .map { Int($0.rounded(.towardZero)) } ?? 0
    }
}

/// 其他语言版本（asmr.one 的多语言译本关联）。
struct TranslationInfo: Codable, Equatable, Hashable, Identifiable, Sendable {
    let id: Int
    let lang: String
    let title: String
    let sourceId: String
    let isOriginal: Bool
    let sourceType: String

    enum CodingKeys: String, CodingKey {
        case id, lang, title
        case sourceId = "source_id"
        case isOriginal = "is_original"
        case sourceType = "source_type"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(Int.self, forKey: .id)) ?? 0
        lang = (try? c.decode(String.self, forKey: .lang)) ?? ""
        title = (try? c.decode(String.self, forKey: .title)) ?? ""
        sourceId = (try? c.decode(String.self, forKey: .sourceId)) ?? ""
        isOriginal = (try? c.decode(Bool.self, forKey: .isOriginal)) ?? false
        sourceType = (try? c.decode(String.self, forKey: .sourceType)) ?? ""
    }
}

/// 主站返回的当前作品译本元信息（`translation_info`）。
struct WorkTranslationMetadata: Codable, Equatable, Hashable, Sendable {
    let lang: String
    let isOriginal: Bool
    let parentWorkno: String
    let originalWorkno: String

    enum CodingKeys: String, CodingKey {
        case lang
        case isOriginal = "is_original"
        case parentWorkno = "parent_workno"
        case originalWorkno = "original_workno"
    }

    init(lang: String = "",
         isOriginal: Bool = false,
         parentWorkno: String = "",
         originalWorkno: String = "") {
        self.lang = lang
        self.isOriginal = isOriginal
        self.parentWorkno = parentWorkno
        self.originalWorkno = originalWorkno
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        lang = (try? c.decode(String.self, forKey: .lang)) ?? ""
        isOriginal = (try? c.decode(Bool.self, forKey: .isOriginal)) ?? false
        parentWorkno = (try? c.decode(String.self, forKey: .parentWorkno)) ?? ""
        originalWorkno = (try? c.decode(String.self, forKey: .originalWorkno)) ?? ""
    }
}

/// 主站返回的关联语言版本摘要（`language_editions`）。
struct WorkLanguageEdition: Codable, Equatable, Hashable, Sendable {
    let lang: String
    let label: String
    let workno: String

    init(lang: String = "", label: String = "", workno: String = "") {
        self.lang = lang
        self.label = label
        self.workno = workno
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        lang = (try? c.decode(String.self, forKey: .lang)) ?? ""
        label = (try? c.decode(String.self, forKey: .label)) ?? ""
        workno = (try? c.decode(String.self, forKey: .workno)) ?? ""
    }
}

// MARK: - 解码用的额外键

private extension Work {
    enum ExtraKeys: String, CodingKey {
        case ageCategoryString = "age_category_string"
    }
}
