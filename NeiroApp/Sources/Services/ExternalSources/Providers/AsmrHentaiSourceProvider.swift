import Foundation
import OSLog

/// 独立只读挂载；站点日文元数据、目录版本与轨道 ID 均保留来源语义。
struct AsmrHentaiSourceProvider: ExternalSourceProvider {
    let descriptor: ExternalSourceDescriptor
    private let session: URLSession
    private let client: AsmrHentaiClient
    private let catalog: ExternalDLsiteMetadataClient
    private let pager = FixedPageSourcePager<Work>()
    private static let metadataConcurrency = 4
    private static let logger = Logger(subsystem: "Neiro", category: "AsmrHentaiMetadata")

    init(session: URLSession? = nil) {
        var capabilities = SourceCapabilities.readOnlyExternal
        capabilities.requiresCustomMediaHeaders = true
        capabilities.supportsAudioEffects = true
        descriptor = ExternalSourceDescriptor(
            providerID: ExternalSourceID.asmrHentaiProvider,
            instanceID: ExternalSourceID.asmrHentaiInstance,
            displayName: "ASMRHentai", badgeName: "ASMRHentai",
            baseURL: URL(string: "https://asmrhentai.net")!, capabilities: capabilities)
        let resolved = session ?? ExternalSourceRequestFactory.makeSession()
        self.session = resolved
        client = AsmrHentaiClient(session: resolved)
        catalog = session == nil
            ? ExternalDLsiteMetadataClient.shared
            : ExternalDLsiteMetadataClient(session: resolved)
    }

    func list(_ request: ExternalSourceListRequest) async throws -> ExternalSourcePage<Work> {
        guard request.page > 0, (1...100).contains(request.pageSize),
              request.directory == nil else {
            throw ExternalSourceError.invalidResponse
        }
        guard request.category == nil, request.entity == nil else {
            throw ExternalSourceError.unsupportedFilter
        }
        let supportedSorts: Set<ExternalSourceSortOrder> = [.latest, .latestRelease, .latestUpload]
        guard supportedSorts.contains(request.sortOrder) else {
            throw ExternalSourceError.unsupportedFilter
        }
        let trimmed = request.keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return try await searchPage(keyword: trimmed, direction: request.sortDirection,
                                        page: request.page, pageSize: request.pageSize)
        }
        let sort: AsmrHentaiDiscoverSort = (request.sortOrder == .latestUpload) ? .latestUpload : .latestRelease
        return try await browsePage(sort: sort, direction: request.sortDirection,
                                    page: request.page, pageSize: request.pageSize)
    }

    func browse(page: Int, pageSize: Int) async throws -> ExternalSourcePage<Work> {
        try await browsePage(sort: .latestUpload, direction: .desc, page: page, pageSize: pageSize)
    }

    func search(keyword: String, page: Int, pageSize: Int) async throws -> ExternalSourcePage<Work> {
        try await searchPage(keyword: keyword, direction: .desc, page: page, pageSize: pageSize)
    }

    private func browsePage(sort: AsmrHentaiDiscoverSort,
                            direction: ExternalSourceSortDirection,
                            page: Int, pageSize: Int) async throws -> ExternalSourcePage<Work> {
        try validatePagination(page: page, pageSize: pageSize)
        let key = sort == .latestUpload ? "browse" : "browse:release"
        let result = try await directedPage(key: key, page: page, pageSize: pageSize,
                                            sourcePageSize: AsmrHentaiClient.browsePageSize,
                                            direction: direction) { sourcePage in
            let response = try await client.browse(page: sourcePage, sort: sort)
            return try workPage(response.works, page: sourcePage, pageSize: AsmrHentaiClient.browsePageSize,
                                totalPages: response.totalPages)
        }
        return try await enrichPage(result)
    }

    private func searchPage(keyword: String, direction: ExternalSourceSortDirection,
                            page: Int, pageSize: Int) async throws -> ExternalSourcePage<Work> {
        try validatePagination(page: page, pageSize: pageSize)
        let query = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, query.utf8.count <= 2_048,
              query.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw ExternalSourceError.invalidResponse
        }
        // Search 会为未命中的 RJ 返回相近作品；完整番号必须走有身份校验的精确详情入口。
        if let key = ExternalRJPattern.normalized(query) {
            guard page == 1 else { throw ExternalSourceError.invalidResponse }
            let works: [Work]
            do {
                works = [try await fetchWork(ref: SourceWorkRef(descriptor: descriptor, rawWorkKey: key))]
            } catch ExternalSourceError.workNotFound {
                works = []
            }
            return ExternalSourcePage(items: works, page: page, pageSize: pageSize, totalCount: works.count)
        }
        let result = try await directedPage(key: "search:\(query)", page: page, pageSize: pageSize,
                                            sourcePageSize: AsmrHentaiClient.searchPageSize,
                                            direction: direction) { sourcePage in
            let response = try await client.search(keyword: query, page: sourcePage)
            return try workPage(response.works, page: sourcePage, pageSize: AsmrHentaiClient.searchPageSize,
                                totalPages: response.totalPages)
        }
        return try await enrichPage(result)
    }

    /// 正序复用降序分页器与缓存：按总条数反算降序页段并局部倒排，避免倒置底层页码破坏末页计数。
    private func directedPage(
        key: String, page: Int, pageSize: Int, sourcePageSize: Int,
        direction: ExternalSourceSortDirection,
        load: @escaping @Sendable (Int) async throws -> ExternalSourcePage<Work>
    ) async throws -> ExternalSourcePage<Work> {
        if direction == .desc {
            return try await pager.page(key: key, page: page, pageSize: pageSize,
                                          sourcePageSize: sourcePageSize, load: load)
        }
        let first = try await pager.page(key: key, page: 1, pageSize: pageSize,
                                         sourcePageSize: sourcePageSize, load: load)
        guard let total = first.totalCount else { throw ExternalSourceError.invalidResponse }
        if total == 0 {
            return ExternalSourcePage(items: [], page: page, pageSize: pageSize, totalCount: 0)
        }
        let totalPages = Pagination.pageCount(totalCount: total, pageSize: pageSize)
        guard page <= totalPages else { throw ExternalSourceError.invalidResponse }

        let start = (page - 1) * pageSize
        let end = min(total, page * pageSize)
        let revStart = max(0, total - end)
        let revEnd = max(0, total - start)
        let firstDescPage = revStart / pageSize + 1
        let lastDescPage = max(firstDescPage, (revEnd - 1) / pageSize + 1)

        var combined: [Work] = []
        for descPage in firstDescPage...lastDescPage {
            let chunk = descPage == 1
                ? first
                : try await pager.page(key: key, page: descPage, pageSize: pageSize,
                                       sourcePageSize: sourcePageSize, load: load)
            combined.append(contentsOf: chunk.items)
        }
        let chunkOrigin = (firstDescPage - 1) * pageSize
        let sliceLower = min(combined.count, max(0, revStart - chunkOrigin))
        let sliceUpper = min(combined.count, max(sliceLower, revEnd - chunkOrigin))
        let reversed = Array(combined[sliceLower..<sliceUpper].reversed())
        return ExternalSourcePage(items: reversed, page: page, pageSize: pageSize, totalCount: total)
    }

    func fetchWork(ref: SourceWorkRef) async throws -> Work {
        try validate(ref)
        let info = try await client.info(for: ref.rawWorkKey)
        async let productsTask = catalogProducts(for: [info.key])
        async let richTask = richProduct(for: info.key)
        let products = try await productsTask
        let rich = try await richTask
        return try makeWork(key: info.key, title: info.title, circle: info.circle,
                            info: info, product: products[info.key], rich: rich)
    }

    func fetchTracks(ref: SourceWorkRef) async throws -> [TrackNode] {
        try validate(ref)
        let info = try await client.info(for: ref.rawWorkKey)
        return try fileTree(info)
    }

    func enrichTracks(_ tracks: [TrackNode], ref: SourceWorkRef) async -> [TrackNode] {
        guard (try? validate(ref)) != nil, !tracks.isEmpty else { return tracks }
        let trackKeys = Array(Set(tracks.flatMap { $0.flattenAudio() }
            .compactMap { $0.size == nil ? $0.sourceTrackMount?.rawTrackKey : nil }))
        guard !trackKeys.isEmpty else { return tracks }

        let sizesByKey: [String: Int] = await withTaskGroup(of: (String, Int?).self) { group in
            var iterator = trackKeys.makeIterator()
            for _ in 0..<Self.metadataConcurrency {
                if let key = iterator.next() {
                    group.addTask { (key, await fetchTrackByteSize(workKey: ref.rawWorkKey, trackKey: key)) }
                }
            }
            var result: [String: Int] = [:]
            for await (key, size) in group {
                if let size { result[key] = size }
                if let next = iterator.next() {
                    group.addTask { (next, await fetchTrackByteSize(workKey: ref.rawWorkKey, trackKey: next)) }
                }
            }
            return result
        }
        guard !sizesByKey.isEmpty else { return tracks }
        return Self.applyingSizes(sizesByKey, to: tracks)
    }

    func resolveMedia(track: SourceTrackRef) async throws -> ResolvedExternalMedia {
        try validate(track.work)
        try AsmrHentaiClient.validateTrackKey(track.rawTrackKey)
        let info = try await client.info(for: track.work.rawWorkKey)
        let nodes = try fileTree(info)
        guard nodes.flatMap({ $0.flattenAudio() }).contains(where: {
            $0.sourceTrackMount?.rawTrackKey == track.rawTrackKey
        }) else { throw ExternalSourceError.mediaNotFound }
        return ResolvedExternalMedia(
            url: mediaURL(workKey: info.key, file: "\(track.rawTrackKey).opus"),
            headers: AsmrHentaiClient.mediaHeaders, userAgent: ExternalSourceRequestFactory.userAgent,
            kind: .progressiveAudio, supportsByteRangeCache: false,
            supportsAudioEffects: true, expiresAt: nil)
    }

    func invalidateDirectoryCache() async {
        await pager.invalidate()
        await client.invalidateCache()
        if catalog !== ExternalDLsiteMetadataClient.shared {
            await catalog.invalidateCache()
        }
    }

    private func validate(_ ref: SourceWorkRef) throws {
        guard ref.descriptor.identityKey == descriptor.identityKey else {
            throw ExternalSourceError.invalidResponse
        }
        try AsmrHentaiClient.validateWorkKey(ref.rawWorkKey)
    }

    private func validatePagination(page: Int, pageSize: Int) throws {
        guard page > 0, (1...100).contains(pageSize) else { throw ExternalSourceError.invalidResponse }
    }

    private func workPage(_ summaries: [AsmrHentaiSummary], page: Int, pageSize: Int,
                          totalPages: Int) throws -> ExternalSourcePage<Work> {
        guard totalPages >= 0, summaries.count <= pageSize,
              summaries.isEmpty || (totalPages > 0 && page <= totalPages) else {
            throw ExternalSourceError.invalidResponse
        }
        var keys = Set<String>()
        let works = try summaries.map { summary in
            guard keys.insert(summary.key).inserted else { throw ExternalSourceError.invalidResponse }
            return try makeWork(key: summary.key, title: summary.title, circle: summary.circle)
        }
        return ExternalSourcePage(items: works, page: page, pageSize: pageSize, totalPages: totalPages)
    }

    /// 只补用户实际要显示的这一页，避免给分页计数读取的源站末页逐项请求详情。
    private func enrichPage(_ page: ExternalSourcePage<Work>) async throws -> ExternalSourcePage<Work> {
        let keys = try page.items.map { work -> String in
            guard let mount = work.sourceMount, mount.belongs(to: descriptor) else {
                throw ExternalSourceError.invalidResponse
            }
            return mount.rawWorkKey
        }
        async let productsRequest = catalogProducts(for: keys)
        async let richRequest = richProducts(for: keys)
        let infos = try await listInfos(for: keys)
        let products = try await productsRequest
        let richMap = try await richRequest
        try Task.checkCancellation()
        let works = try zip(keys, page.items).map { key, work in
            try makeWork(key: key, title: work.title, circle: work.circleName,
                         info: infos[key], product: products[key], rich: richMap[key])
        }
        guard let totalCount = page.totalCount else { throw ExternalSourceError.invalidResponse }
        return ExternalSourcePage(items: works, page: page.page, pageSize: page.pageSize, totalCount: totalCount)
    }

    private func listInfos(for keys: [String]) async throws -> [String: AsmrHentaiInfo] {
        try await withThrowingTaskGroup(of: AsmrHentaiInfo?.self) { group in
            var iterator = keys.makeIterator()
            for _ in 0..<Self.metadataConcurrency {
                if let key = iterator.next() { group.addTask { try await listInfo(for: key) } }
            }
            var infos: [String: AsmrHentaiInfo] = [:]
            for try await info in group {
                if let info { infos[info.key] = info }
                if let key = iterator.next() { group.addTask { try await listInfo(for: key) } }
            }
            return infos
        }
    }

    private func listInfo(for key: String) async throws -> AsmrHentaiInfo? {
        do {
            try Task.checkCancellation()
            return try await client.info(for: key)
        } catch {
            try Self.rethrowCancellation(error)
            // 列表摘要已经证明作品存在；可选详情失败保留摘要，不把单项失败变成整页空白。
            Self.logger.error("ASMRHentai 资料未补齐 \(key, privacy: .public)：\(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private func catalogProducts(for keys: [String]) async throws -> [String: ExternalDLsiteProduct] {
        do {
            return try await catalog.products(for: keys)
        } catch {
            try Self.rethrowCancellation(error)
            Self.logger.error("DLsite 资料未补齐 \(keys.joined(separator: ","), privacy: .public)：\(error.localizedDescription, privacy: .public)")
            return [:]
        }
    }

    private func richProducts(for keys: [String]) async throws -> [String: ExternalDLsiteRichProduct] {
        try await withThrowingTaskGroup(of: (String, ExternalDLsiteRichProduct?).self) { group in
            var iterator = keys.makeIterator()
            for _ in 0..<3 {
                if let key = iterator.next() {
                    group.addTask { (key, try await richProduct(for: key, allowHTMLFallback: false)) }
                }
            }
            var result: [String: ExternalDLsiteRichProduct] = [:]
            for try await (key, rich) in group {
                if let rich { result[key] = rich }
                if let next = iterator.next() {
                    group.addTask { (next, try await richProduct(for: next, allowHTMLFallback: false)) }
                }
            }
            return result
        }
    }

    private func richProduct(for key: String, allowHTMLFallback: Bool = true) async throws -> ExternalDLsiteRichProduct? {
        do {
            try Task.checkCancellation()
            return try await catalog.richProduct(for: key, allowHTMLFallback: allowHTMLFallback)
        } catch {
            try Self.rethrowCancellation(error)
            return nil
        }
    }

    private static func rethrowCancellation(_ error: Error) throws {
        if error is CancellationError || (error as? URLError)?.code == .cancelled {
            throw CancellationError()
        }
        try Task.checkCancellation()
    }

    private func makeWork(key: String, title: String, circle: String?,
                          info: AsmrHentaiInfo? = nil, product: ExternalDLsiteProduct? = nil,
                          rich: ExternalDLsiteRichProduct? = nil) throws -> Work {
        try AsmrHentaiClient.validateWorkKey(key)
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ExternalSourceError.invalidResponse
        }
        let displayTitle = rich?.normalizedTitle ?? product?.name ?? info?.title ?? title
        let resolvedCircle = rich?.normalizedCircleName ?? info?.circle ?? circle
        let pageURL = descriptor.baseURL.appendingPathComponent(key)
        var work = try Work(id: 0, title: displayTitle, sourceId: key, sourceUrl: pageURL.absoluteString,
                        circleName: resolvedCircle,
                        sourceMount: SourceMountIdentity(
                            providerID: descriptor.providerID, instanceID: descriptor.instanceID,
                            rawWorkKey: key, catalogRJ: key, sourcePageURL: pageURL,
                            coverURL: rich?.normalizedCoverURL ?? ExternalDLsiteArtwork.coverURL(catalogRJ: key),
                            displayTitle: displayTitle, sourceBadge: descriptor.badgeName))
        if info != nil || product != nil || rich != nil {
            let publishedDate: String?
            if let timestamp = info?.publishedAt {
                let formatter = ISO8601DateFormatter()
                formatter.formatOptions = [.withFullDate]
                formatter.timeZone = TimeZone(secondsFromGMT: 0)
                publishedDate = formatter.string(from: Date(timeIntervalSince1970: timestamp))
            } else {
                publishedDate = nil
            }
            let fallbackGenres = info?.genres.map { Self.japaneseGenres[$0] ?? $0 } ?? []
            let resolvedGenres = (rich?.genreNames.isEmpty == false) ? (rich?.genreNames ?? []) : fallbackGenres
            let resolvedAge = rich?.normalizedAgeRating ?? Self.normalizedAgeRating(info?.ageRating)
            let totalDuration = info.flatMap { Self.totalAudioDurationSeconds(in: $0.directories) }
            work.externalMetadata = ExternalWorkMetadata(
                price: product?.price ?? rich?.price,
                officialPrice: product?.officialPrice ?? rich?.officialPrice,
                isOnSale: product?.isSale ?? rich?.isSale ?? false,
                discountRate: product?.discountRate ?? rich?.discountRate,
                rating: product?.rateAverage2dp ?? product?.rateAverage ?? rich?.rateAverage2dp ?? rich?.rateAverage,
                ratingCount: product?.rateCount ?? rich?.rateCount,
                reviewCount: product?.reviewCount ?? rich?.reviewCount,
                salesCount: product?.dlCount ?? rich?.dlCount,
                releaseDate: product?.registDate ?? rich?.registDate,
                publishedDate: publishedDate,
                genres: resolvedGenres,
                circleName: resolvedCircle,
                voiceActors: rich?.voiceActorNames ?? [],
                ageRating: resolvedAge,
                totalDurationSeconds: totalDuration,
                hasCatalogEnrichment: product != nil || rich != nil || info != nil
            )
        }
        return work
    }

    private func fileTree(_ info: AsmrHentaiInfo) throws -> [TrackNode] {
        var keys = Set<String>()
        func nodes(_ groups: [AsmrHentaiInfo.Directory], path: [Int]) throws -> [TrackNode] {
            if groups.isEmpty { return [] }
            guard path.count < 32 else { throw ExternalSourceError.invalidResponse }
            return try groups.enumerated().flatMap { index, group -> [TrackNode] in
                let directoryPath = path + [index]
                var children = try group.tracks.map { audio -> TrackNode in
                    try AsmrHentaiClient.validateTrackKey(audio.key)
                    guard keys.insert(audio.key).inserted,
                          !audio.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        throw ExternalSourceError.invalidResponse
                    }
                    // 地址留给 resolveMedia 安装请求头，避免直接播放时丢失来源上下文。
                    return try TrackNode(type: .audio, title: audio.title, hash: audio.key,
                        mediaDownloadUrl: mediaURL(workKey: info.key, file: "\(audio.key).opus").absoluteString,
                        duration: audio.duration, sourceTrackMount: SourceTrackMount(rawTrackKey: audio.key))
                }
                children += try nodes(group.children ?? [], path: directoryPath)
                // 无名称的根包装不是来源目录，不制造“未命名”文件夹。
                if group.title.isEmpty { return children }
                let key = "folder:" + directoryPath.map(String.init).joined(separator: "/")
                return [try TrackNode(type: .folder, title: group.title, hash: key, children: children,
                                      sourceTrackMount: SourceTrackMount(rawTrackKey: key))]
            }
        }
        return try nodes(info.directories, path: [])
    }

    private func mediaURL(workKey: String, file: String) -> URL {
        AsmrHentaiClient.apiURL.appendingPathComponent("storage")
            .appendingPathComponent(workKey).appendingPathComponent(file)
    }

    private func fetchTrackByteSize(workKey: String, trackKey: String) async -> Int? {
        guard (try? AsmrHentaiClient.validateTrackKey(trackKey)) != nil else { return nil }
        let url = mediaURL(workKey: workKey, file: "\(trackKey).opus")
        guard var request = try? ExternalSourceRequestFactory.makeGET(url) else { return nil }
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        for (name, value) in AsmrHentaiClient.mediaHeaders { request.setValue(value, forHTTPHeaderField: name) }
        guard let (_, response) = try? await AppNetworkSessions.shared.current(session).bytes(for: request),
              let status = ExternalHTTPValidator.statusCode(response) else {
            return nil
        }
        if status == 206, let range = ExternalHTTPValidator.header(response, name: "Content-Range"),
           let slash = range.lastIndex(of: "/"),
           let total = Int(range[range.index(after: slash)...].trimmingCharacters(in: .whitespacesAndNewlines)),
           total > 0 {
            return total
        }
        if status == 200,
           response.expectedContentLength > 0,
           response.expectedContentLength <= Int64(Int.max) {
            return Int(response.expectedContentLength)
        }
        return nil
    }

    private static func applyingSizes(_ sizesByKey: [String: Int], to nodes: [TrackNode]) -> [TrackNode] {
        nodes.map { node in
            if node.isFolder, let children = node.children {
                let updatedChildren = applyingSizes(sizesByKey, to: children)
                return (try? TrackNode(
                    type: node.type, title: node.title, hash: node.hash, work: node.work,
                    workTitle: node.workTitle, mediaStreamUrl: node.mediaStreamUrl,
                    mediaDownloadUrl: node.mediaDownloadUrl, size: node.size, duration: node.duration,
                    children: updatedChildren, sourceTrackMount: node.sourceTrackMount,
                    sourceModifiedAt: node.sourceModifiedAt
                )) ?? node
            }
            guard node.isAudio, let key = node.sourceTrackMount?.rawTrackKey,
                  let size = sizesByKey[key] else { return node }
            return (try? TrackNode(
                type: node.type, title: node.title, hash: node.hash, work: node.work,
                workTitle: node.workTitle, mediaStreamUrl: node.mediaStreamUrl,
                mediaDownloadUrl: node.mediaDownloadUrl, size: size, duration: node.duration,
                children: node.children, sourceTrackMount: node.sourceTrackMount,
                sourceModifiedAt: node.sourceModifiedAt
            )) ?? node
        }
    }

    private static func normalizedAgeRating(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let lower = raw.lowercased()
        if lower == "safe" || lower == "general" || lower == "all" { return "全年龄" }
        if lower == "r15" { return "R15" }
        if lower == "adult" || lower == "r18" { return "R18" }
        return raw
    }

    private static func totalAudioDurationSeconds(in directories: [AsmrHentaiInfo.Directory]) -> Int? {
        let total = primaryBranchDuration(directories)
        let rounded = Int(total.rounded())
        return rounded > 0 ? rounded : nil
    }

    private static func primaryBranchDuration(_ directories: [AsmrHentaiInfo.Directory]) -> Double {
        let candidates = directories.map { branchDuration(of: $0) }.filter { $0 > 0 }
        return candidates.max() ?? 0
    }

    private static func branchDuration(of directory: AsmrHentaiInfo.Directory) -> Double {
        let direct = directory.tracks.reduce(0.0) { $0 + max(0, $1.duration) }
        let nested = primaryBranchDuration(directory.children ?? [])
        return direct + nested
    }

    /// 源站日文 UI 的标签词典；未收录的新标签与源站一样保留原值。
    private static let japaneseGenres: [String: String] = [
        "Accent": "方言",
        "Athlete": "スポーツ選手",
        "Bunny Girl": "バニーガール",
        "Childhood Friend": "幼なじみ",
        "Clerk": "店員",
        "Fantasy": "ファンタジー",
        "Futa": "フタナリ",
        "Gal": "ギャル",
        "Idol": "アイドル",
        "Kemono": "ケモノ",
        "Kimono": "着物",
        "Languid": "ダウナー",
        "Loli": "ロリ",
        "Maid": "メイド",
        "Miko": "巫女",
        "Ninja": "くノ一",
        "Non-Human": "人外娘",
        "Nun": "シスター",
        "Nurse": "ナース",
        "Older Female": "お姉さん",
        "Servant": "主従",
        "Sister": "姉妹",
        "Student": "学生",
        "Succubus": "サキュバス",
        "Teacher": "教師",
        "Twins": "双子",
        "Upper Class": "お嬢様",
        "VTuber": "VTuber",
        "Yandere": "ヤンデレ",
        "Younger Female": "小女",
        "Anal": "アナル",
        "Blow Job": "フェラチオ",
        "Corruption": "洗脳",
        "Creampie": "中出し",
        "Cuckoldry": "寝取られ",
        "Femdom": "男性受け",
        "Foot Job": "足コキ",
        "Group Play": "輪姦",
        "Hand Job": "手コキ",
        "Masturbation": "オナニー",
        "Yuri": "百合"
    ]
}
