import Foundation
import OSLog

/// 独立只读挂载；站点日文元数据、目录版本与轨道 ID 均保留来源语义。
struct AsmrHentaiSourceProvider: ExternalSourceProvider {
    let descriptor: ExternalSourceDescriptor
    private let client: AsmrHentaiClient
    private let catalog: ExternalDLsiteMetadataClient
    private let pager = FixedPageSourcePager<Work>()
    private static let metadataConcurrency = 4
    private static let logger = Logger(subsystem: "Neiro", category: "AsmrHentaiMetadata")

    init(session: URLSession = ExternalSourceRequestFactory.makeSession()) {
        var capabilities = SourceCapabilities.readOnlyExternal
        capabilities.requiresCustomMediaHeaders = true
        capabilities.supportsAudioEffects = true
        descriptor = ExternalSourceDescriptor(
            providerID: ExternalSourceID.asmrHentaiProvider,
            instanceID: ExternalSourceID.asmrHentaiInstance,
            displayName: "ASMRHentai", badgeName: "ASMRHentai",
            baseURL: URL(string: "https://asmrhentai.net")!, capabilities: capabilities)
        client = AsmrHentaiClient(session: session)
        catalog = ExternalDLsiteMetadataClient(session: session)
    }

    func browse(page: Int, pageSize: Int) async throws -> ExternalSourcePage<Work> {
        try validatePagination(page: page, pageSize: pageSize)
        let result = try await pager.page(key: "browse", page: page, pageSize: pageSize,
                                          sourcePageSize: AsmrHentaiClient.browsePageSize) { sourcePage in
            let response = try await client.browse(page: sourcePage)
            return try workPage(response.works, page: sourcePage, pageSize: AsmrHentaiClient.browsePageSize,
                                totalPages: response.totalPages)
        }
        return try await enrichPage(result)
    }

    func search(keyword: String, page: Int, pageSize: Int) async throws -> ExternalSourcePage<Work> {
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
        let result = try await pager.page(key: "search:\(query)", page: page, pageSize: pageSize,
                                          sourcePageSize: AsmrHentaiClient.searchPageSize) { sourcePage in
            let response = try await client.search(keyword: query, page: sourcePage)
            return try workPage(response.works, page: sourcePage, pageSize: AsmrHentaiClient.searchPageSize,
                                totalPages: response.totalPages)
        }
        return try await enrichPage(result)
    }

    func fetchWork(ref: SourceWorkRef) async throws -> Work {
        try validate(ref)
        let info = try await client.info(for: ref.rawWorkKey)
        let products = try await catalogProducts(for: [info.key])
        return try makeWork(key: info.key, title: info.title, circle: info.circle,
                            info: info, product: products[info.key])
    }

    func fetchTracks(ref: SourceWorkRef) async throws -> [TrackNode] {
        try validate(ref)
        let info = try await client.info(for: ref.rawWorkKey)
        return try fileTree(info)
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
        await catalog.invalidateCache()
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
        let infos = try await listInfos(for: keys)
        let products = try await productsRequest
        try Task.checkCancellation()
        let works = try zip(keys, page.items).map { key, work in
            try makeWork(key: key, title: work.title, circle: work.circleName,
                         info: infos[key], product: products[key])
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

    private static func rethrowCancellation(_ error: Error) throws {
        if error is CancellationError || (error as? URLError)?.code == .cancelled {
            throw CancellationError()
        }
        try Task.checkCancellation()
    }

    private func makeWork(key: String, title: String, circle: String?,
                          info: AsmrHentaiInfo? = nil, product: ExternalDLsiteProduct? = nil) throws -> Work {
        try AsmrHentaiClient.validateWorkKey(key)
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ExternalSourceError.invalidResponse
        }
        let displayTitle = product?.name ?? info?.title ?? title
        let pageURL = descriptor.baseURL.appendingPathComponent(key)
        var work = try Work(id: 0, title: displayTitle, sourceId: key, sourceUrl: pageURL.absoluteString,
                        circleName: info?.circle ?? circle,
                        sourceMount: SourceMountIdentity(
                            providerID: descriptor.providerID, instanceID: descriptor.instanceID,
                            rawWorkKey: key, catalogRJ: key, sourcePageURL: pageURL,
                            coverURL: ExternalDLsiteArtwork.coverURL(catalogRJ: key),
                            displayTitle: displayTitle, sourceBadge: descriptor.badgeName))
        if info != nil || product != nil {
            let publishedDate: String?
            if let timestamp = info?.publishedAt {
                let formatter = ISO8601DateFormatter()
                formatter.formatOptions = [.withFullDate]
                formatter.timeZone = TimeZone(secondsFromGMT: 0)
                publishedDate = formatter.string(from: Date(timeIntervalSince1970: timestamp))
            } else {
                publishedDate = nil
            }
            work.externalMetadata = ExternalWorkMetadata(
                price: product?.price, officialPrice: product?.officialPrice, isOnSale: product?.isSale ?? false,
                discountRate: product?.discountRate, rating: product?.rateAverage2dp ?? product?.rateAverage,
                ratingCount: product?.rateCount, salesCount: product?.dlCount, releaseDate: product?.registDate,
                publishedDate: publishedDate, genres: info?.genres.map { Self.japaneseGenres[$0] ?? $0 } ?? [])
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
