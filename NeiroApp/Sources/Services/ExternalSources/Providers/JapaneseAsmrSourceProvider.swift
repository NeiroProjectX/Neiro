import Foundation

/// WordPress 的公开 HTML 来源；媒体始终由本作品页面发现，不按 RJ 猜测备用地址。
actor JapaneseAsmrSourceProvider: ExternalSourceProvider {
    nonisolated let descriptor: ExternalSourceDescriptor
    nonisolated var requiresListMetadataEnrichment: Bool { true }
    nonisolated var supportsBatchMetadataEnrichment: Bool { true }

    private let session: URLSession
    private let dlsiteClient: ExternalDLsiteMetadataClient
    private let enrichDetailCatalog: Bool
    private let usesSharedVerification: Bool
    private let makeHTMLRequest: @Sendable (URL) async throws -> URLRequest
    private let listingPager = FixedPageSourcePager<Work>()
    private var lastDetail: JapaneseAsmrParsedWork?
    private var detailTasks: [Int: Task<JapaneseAsmrParsedWork, Error>] = [:]
    private var durationCache: [String: Double] = [:]
    private var generation: UInt64 = 0

    struct CategoryDefinition: Sendable {
        let termID: Int
        let name: String
        let slug: String
        let archivePath: String
    }

    static let categoryDefinitions: [CategoryDefinition] = [
        CategoryDefinition(termID: 5, name: "百合", slug: "tag/yuri-girls-love", archivePath: "/tag/yuri-girls-love/"),
        CategoryDefinition(termID: 6, name: "男娘", slug: "otokonoko", archivePath: "/category/otokonoko/"),
        CategoryDefinition(termID: 7, name: "扶他", slug: "futanari", archivePath: "/category/futanari/"),
        CategoryDefinition(termID: 2, name: "R15", slug: "rating/r-15", archivePath: "/category/rating/r-15/"),
        CategoryDefinition(termID: 3, name: "R18", slug: "rating/maniax", archivePath: "/category/rating/maniax/"),
        CategoryDefinition(termID: 4, name: "R18G", slug: "rating/extreme", archivePath: "/category/rating/extreme/"),
        CategoryDefinition(termID: 1, name: "全年龄", slug: "rating/sfw", archivePath: "/category/rating/sfw/")
    ]

    nonisolated static let sharedDescriptor: ExternalSourceDescriptor = {
        var capabilities = SourceCapabilities.readOnlyExternal
        capabilities.supportsProgressiveDownload = false
        capabilities.requiresCustomMediaHeaders = true
        return ExternalSourceDescriptor(
            providerID: ExternalSourceID.japaneseAsmrProvider,
            instanceID: ExternalSourceID.japaneseAsmrInstance,
            displayName: "JapaneseASMR", badgeName: "JapaneseASMR",
            baseURL: URL(string: "https://japaneseasmr.com/")!, capabilities: capabilities)
    }()

    init(session: URLSession? = nil,
         verificationSession: JapaneseAsmrVerificationSession? = nil,
         catalogSession: URLSession? = nil,
         enrichDetailCatalog: Bool? = nil) {
        self.descriptor = Self.sharedDescriptor
        let resolvedSession = session ?? ExternalSourceRequestFactory.makeSession()
        self.session = resolvedSession
        self.dlsiteClient = (session == nil && catalogSession == nil)
            ? ExternalDLsiteMetadataClient.shared
            : ExternalDLsiteMetadataClient(session: catalogSession ?? resolvedSession)
        // 默认在生产环境（session == nil）自动补充详情 DLsite/时长；测试显式注入时可按需控制请求次数。
        self.enrichDetailCatalog = enrichDetailCatalog ?? (session == nil || catalogSession != nil)
        let usesSharedVerification = session == nil && verificationSession == nil
        self.usesSharedVerification = usesSharedVerification
        let usesSharedStorage = session == nil
        self.makeHTMLRequest = { url in
            if let verificationSession { return try await verificationSession.request(for: url) }
            if usesSharedStorage { return try await JapaneseAsmrVerificationSession.shared.request(for: url) }
            return try JapaneseAsmrVerificationSession.anonymousRequest(for: url)
        }
    }

    func fetchCategories() async throws -> [SourceEntityRef] {
        Self.categoryDefinitions.map {
            SourceEntityRef(descriptor: descriptor, taxonomy: .category,
                            termID: $0.termID, name: $0.name, slug: $0.slug)
        }
    }

    static func supportedTimeRanges(for sortOrder: ExternalSourceSortOrder) -> [ExternalSourceSortTimeRange] {
        switch sortOrder {
        case .mostViewed:
            return [.all, .recent, .month, .sixMonths, .year]
        case .mostCommented:
            return [.all, .week, .twoWeeks, .month, .sixMonths, .year]
        default:
            return []
        }
    }

    func list(_ request: ExternalSourceListRequest) async throws -> ExternalSourcePage<Work> {
        guard request.page > 0, (1...100).contains(request.pageSize), request.directory == nil else {
            throw ExternalSourceError.invalidResponse
        }
        guard request.entity == nil else {
            throw ExternalSourceError.unsupportedFilter
        }
        let supportedSorts: Set<ExternalSourceSortOrder> = [
            .latest, .latestRelease, .oldestRelease, .titleAsc, .titleDesc, .mostViewed, .mostCommented
        ]
        guard supportedSorts.contains(request.sortOrder) else {
            throw ExternalSourceError.unsupportedFilter
        }
        if request.category != nil && request.archiveMonth != nil {
            throw ExternalSourceError.unsupportedFilter
        }
        if request.archiveMonth != nil && request.sortTimeRange != .all {
            throw ExternalSourceError.unsupportedFilter
        }
        let allowedRanges = Self.supportedTimeRanges(for: request.sortOrder)
        if request.sortTimeRange != .all && !allowedRanges.contains(request.sortTimeRange) {
            throw ExternalSourceError.unsupportedFilter
        }
        var categoryArchivePath: String?
        if let category = request.category {
            guard category.descriptor == descriptor, category.taxonomy == .category else {
                throw ExternalSourceError.unsupportedFilter
            }
            guard let matched = Self.categoryDefinitions.first(where: {
                $0.termID == category.termID && $0.slug == category.slug
            }) else {
                throw ExternalSourceError.unsupportedFilter
            }
            categoryArchivePath = matched.archivePath
        }
        let trimmed = request.keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.utf8.count <= 2_048, trimmed.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw ExternalSourceError.invalidResponse
        }
        let archivePath = categoryArchivePath ?? request.archiveMonth?.pathPrefix
        let scopeKey = request.category?.slug ?? request.archiveMonth?.pathPrefix ?? ""
        return try await requestPage(
            keyword: trimmed.isEmpty ? nil : trimmed,
            categorySlug: scopeKey.isEmpty ? nil : scopeKey,
            archivePath: archivePath,
            sortOrder: request.sortOrder,
            sortDirection: request.sortDirection,
            sortTimeRange: request.sortTimeRange,
            page: request.page,
            requestedSize: request.pageSize
        )
    }

    func browse(page: Int, pageSize: Int) async throws -> ExternalSourcePage<Work> {
        try await requestPage(keyword: nil, categorySlug: nil, archivePath: nil,
                              sortOrder: .latest, sortDirection: .desc, sortTimeRange: .all,
                              page: page, requestedSize: pageSize)
    }

    func search(keyword: String, page: Int, pageSize: Int) async throws -> ExternalSourcePage<Work> {
        let query = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        return try await requestPage(keyword: query.isEmpty ? nil : query,
                                      categorySlug: nil, archivePath: nil,
                                      sortOrder: .latest, sortDirection: .desc, sortTimeRange: .all,
                                      page: page, requestedSize: pageSize)
    }

    func fetchWork(ref: SourceWorkRef) async throws -> Work {
        let value = try await detail(for: ref)
        var work = try makeWork(from: value)
        guard enrichDetailCatalog else { return work }
        let catalogRJ = work.sourceMount?.catalogRJ.flatMap { rj in
            (ExternalRJPattern.normalized(rj) == rj && Int(rj.dropFirst(2)) != nil) ? rj : nil
        }
        async let ajaxTask = fetchOptionalAjaxProduct(for: catalogRJ)
        async let richTask = fetchOptionalRichProduct(for: catalogRJ)
        async let durationTask = fetchOptionalDuration(for: value)
        let ajax = await ajaxTask
        let rich = await richTask
        let resolvedDuration = await durationTask
        let durationSeconds = resolvedDuration.flatMap { $0 > 0 ? Int($0.rounded()) : nil }
        work = mergeDLsiteMetadata(into: work, ajax: ajax, rich: rich, durationSeconds: durationSeconds)
        return work
    }

    private func fetchOptionalAjaxProduct(for rj: String?) async -> ExternalDLsiteProduct? {
        guard let rj else { return nil }
        return (try? await dlsiteClient.products(for: [rj]))?[rj]
    }

    private func fetchOptionalRichProduct(for rj: String?) async -> ExternalDLsiteRichProduct? {
        guard let rj else { return nil }
        return try? await dlsiteClient.richProduct(for: rj)
    }

    private func fetchOptionalDuration(for detail: JapaneseAsmrParsedWork) async -> Double? {
        guard detail.tracks.count == 1, let track = detail.tracks.first else { return nil }
        let isCanonicalSingle = track.title == "本編" && track.isHLS
        let key = isCanonicalSingle
            ? Self.trackKey(postID: detail.postID)
            : Self.trackKey(postID: detail.postID, index: 1)
        if track.isHLS {
            return await fetchHLSDuration(for: track.url, rawTrackKey: key)
        }
        if track.formatHint == "mp3" {
            return (await probeMP3Metrics(for: track.url, rawTrackKey: key)).duration
        }
        if ExternalAudioDurationParser.supportsExtension(track.formatHint) {
            return await probeSupportedDuration(for: track.url, formatHint: track.formatHint, rawTrackKey: key)
        }
        return nil
    }

    func enrichCatalogBatchMetrics(_ works: [Work]) async -> [Work] {
        let rjs = catalogRJs(in: works)
        guard !rjs.isEmpty else { return works }
        var ajaxMap: [String: ExternalDLsiteProduct] = [:]
        for start in stride(from: 0, to: rjs.count, by: 100) {
            let chunk = Array(rjs[start..<min(start + 100, rjs.count)])
            if let fetched = try? await dlsiteClient.products(for: chunk) {
                for (k, v) in fetched { ajaxMap[k] = v }
            }
        }
        guard !ajaxMap.isEmpty else { return works }
        return works.map { work in
            guard let rj = work.sourceMount?.catalogRJ, let ajax = ajaxMap[rj] else { return work }
            return mergeDLsiteMetadata(
                into: work,
                ajax: ajax,
                rich: nil,
                durationSeconds: nil,
                deferEnrichmentCompletion: false,
                marksCatalogEnriched: false
            )
        }
    }

    func enrichWorks(_ works: [Work]) async -> [Work] {
        let rjs = catalogRJs(in: works)
        guard !rjs.isEmpty else { return works }
        let ajaxMap = (try? await dlsiteClient.products(for: Array(rjs.prefix(100)))) ?? [:]
        let richMap = await fetchRichProducts(for: rjs, allowHTMLFallback: false)
        let isCooldownActive = await dlsiteClient.isCooldownActive
        return works.map { work in
            guard let rj = work.sourceMount?.catalogRJ else { return work }
            return mergeDLsiteMetadata(
                into: work,
                ajax: ajaxMap[rj],
                rich: richMap[rj],
                durationSeconds: nil,
                deferEnrichmentCompletion: (richMap[rj] == nil || (ajaxMap[rj] == nil && richMap[rj]?.needsMetricsSupplement == true)) && isCooldownActive
            )
        }
    }

    private func catalogRJs(in works: [Work]) -> [String] {
        Array(Set(works.compactMap { work -> String? in
            guard let rj = work.sourceMount?.catalogRJ,
                  ExternalRJPattern.normalized(rj) == rj,
                  Int(rj.dropFirst(2)) != nil else { return nil }
            return rj
        })).sorted()
    }

    func fetchTracks(ref: SourceWorkRef) async throws -> [TrackNode] {
        let detail = try await detail(for: ref)
        guard !detail.tracks.isEmpty else { throw ExternalSourceError.mediaNotFound }
        let isCanonicalSingle = detail.tracks.count == 1
            && detail.tracks[0].title == "本編"
            && detail.tracks[0].isHLS
        return try detail.tracks.enumerated().map { index, track in
            let key = isCanonicalSingle
                ? Self.trackKey(postID: detail.postID)
                : Self.trackKey(postID: detail.postID, index: index + 1)
            let nodeTitle: String
            if isCanonicalSingle || track.isHLS {
                nodeTitle = track.title
            } else {
                let extSuffix = ".\(track.formatHint)"
                nodeTitle = track.title.lowercased().hasSuffix(extSuffix) ? track.title : "\(track.title)\(extSuffix)"
            }
            return try TrackNode(
                type: .audio,
                title: nodeTitle,
                hash: key,
                sourceTrackMount: SourceTrackMount(rawTrackKey: key),
                formatHint: track.formatHint
            )
        }
    }

    func enrichTracks(_ tracks: [TrackNode], ref: SourceWorkRef) async -> [TrackNode] {
        guard !tracks.isEmpty,
              let detail = try? await detail(for: ref),
              !detail.tracks.isEmpty else { return tracks }
        var updated = tracks
        for index in tracks.indices {
            let node = tracks[index]
            guard node.isAudio,
                  let rawKey = node.sourceTrackMount?.rawTrackKey,
                  let trackIndex = Self.trackIndex(for: rawKey, postID: detail.postID, count: detail.tracks.count) else {
                continue
            }
            let parsed = detail.tracks[trackIndex]
            let needsDuration = (node.duration ?? 0) <= 0
            let needsSize = !parsed.isHLS && node.size == nil
            guard needsDuration || needsSize else { continue }
            var resolvedSize = node.size
            var resolvedDuration = node.duration
            if parsed.isHLS {
                if let hlsDuration = await fetchHLSDuration(for: parsed.url, rawTrackKey: rawKey), hlsDuration > 0 {
                    resolvedDuration = hlsDuration
                }
            } else if parsed.formatHint == "mp3" {
                let metrics = await probeMP3Metrics(for: parsed.url, rawTrackKey: rawKey)
                resolvedSize = resolvedSize ?? metrics.size
                if let dur = metrics.duration, dur > 0 {
                    resolvedDuration = dur
                }
            } else if ExternalAudioDurationParser.supportsExtension(parsed.formatHint) {
                if let dur = await probeSupportedDuration(for: parsed.url, formatHint: parsed.formatHint, rawTrackKey: rawKey), dur > 0 {
                    resolvedDuration = dur
                }
            }
            if resolvedSize != node.size || resolvedDuration != node.duration {
                updated[index] = (try? TrackNode(
                    type: node.type, title: node.title, hash: node.hash, work: node.work,
                    workTitle: node.workTitle, mediaStreamUrl: node.mediaStreamUrl,
                    mediaDownloadUrl: node.mediaDownloadUrl, size: resolvedSize, duration: resolvedDuration,
                    children: node.children, sourceTrackMount: node.sourceTrackMount,
                    sourceModifiedAt: node.sourceModifiedAt, formatHint: node.formatHint ?? parsed.formatHint
                )) ?? node
            }
        }
        return updated
    }

    func resolveMedia(track: SourceTrackRef) async throws -> ResolvedExternalMedia {
        let postID = try validate(track.work)
        // 先校验轨道键与作品一致，再请求详情页，避免伪造键触发无效网络请求。
        guard let index = Self.trackSlot(for: track.rawTrackKey, postID: postID) else {
            throw ExternalSourceError.mediaNotFound
        }
        let detail = try await detail(for: track.work)
        guard detail.tracks.indices.contains(index) else {
            throw ExternalSourceError.mediaNotFound
        }
        let selected = detail.tracks[index]
        return ResolvedExternalMedia(
            url: selected.url,
            headers: ["Referer": descriptor.baseURL.absoluteString],
            userAgent: ExternalSourceRequestFactory.userAgent,
            kind: selected.isHLS ? .hls : .progressiveAudio,
            supportsByteRangeCache: false,
            supportsAudioEffects: !selected.isHLS,
            expiresAt: nil
        )
    }

    func invalidateDirectoryCache() async {
        generation &+= 1
        detailTasks.values.forEach { $0.cancel() }
        detailTasks.removeAll()
        lastDetail = nil
        durationCache.removeAll()
        await listingPager.invalidate()
        if dlsiteClient !== ExternalDLsiteMetadataClient.shared {
            await dlsiteClient.invalidateCache()
        }
    }

    private func requestPage(keyword: String?,
                             categorySlug: String?,
                             archivePath: String?,
                             sortOrder: ExternalSourceSortOrder,
                             sortDirection: ExternalSourceSortDirection,
                             sortTimeRange: ExternalSourceSortTimeRange,
                             page: Int,
                             requestedSize: Int) async throws -> ExternalSourcePage<Work> {
        let cacheKey = [
            ExternalSourceIdentity.keyComponent(keyword ?? ""),
            ExternalSourceIdentity.keyComponent(categorySlug ?? ""),
            sortOrder.rawValue,
            sortDirection.rawValue,
            sortTimeRange.rawValue
        ].joined(separator: "|")
        return try await listingPager.page(key: cacheKey, page: page, pageSize: requestedSize,
                                           sourcePageSize: JapaneseAsmrPageParser.pageSize) { sourcePage in
            try await self.sourcePage(
                keyword: keyword,
                archivePath: archivePath,
                sortOrder: sortOrder,
                sortDirection: sortDirection,
                sortTimeRange: sortTimeRange,
                page: sourcePage
            )
        }
    }

    private func sourcePage(keyword: String?,
                            archivePath: String?,
                            sortOrder: ExternalSourceSortOrder,
                            sortDirection: ExternalSourceSortDirection,
                            sortTimeRange: ExternalSourceSortTimeRange,
                            page: Int) async throws -> ExternalSourcePage<Work> {
        var components = URLComponents(url: descriptor.baseURL, resolvingAgainstBaseURL: false)!
        // 站内搜索与分类归档互斥：非空关键字统一走根目录 `/?s=...`。
        let basePath = (keyword == nil ? archivePath : nil) ?? "/"
        if page == 1 {
            components.path = basePath
        } else {
            components.path = basePath == "/" ? "/page/\(page)/" : "\(basePath)page/\(page)/"
        }
        var queryItems: [URLQueryItem] = []
        if let keyword { queryItems.append(URLQueryItem(name: "s", value: keyword)) }
        switch sortOrder {
        case .latest, .latestRelease:
            if sortDirection == .asc {
                queryItems.append(URLQueryItem(name: "orderby", value: "date"))
                queryItems.append(URLQueryItem(name: "order", value: "asc"))
            }
        case .oldestRelease:
            queryItems.append(URLQueryItem(name: "orderby", value: "date"))
            queryItems.append(URLQueryItem(name: "order", value: "asc"))
        case .titleAsc:
            queryItems.append(URLQueryItem(name: "orderby", value: "title"))
            queryItems.append(URLQueryItem(name: "order", value: "asc"))
        case .titleDesc:
            queryItems.append(URLQueryItem(name: "orderby", value: "title"))
            queryItems.append(URLQueryItem(name: "order", value: "desc"))
        case .mostViewed:
            queryItems.append(URLQueryItem(name: "orderby", value: "post_views"))
            queryItems.append(URLQueryItem(name: "order", value: "desc"))
            if let value = sortTimeRange.japaneseAsmrQueryValue {
                queryItems.append(URLQueryItem(name: "date", value: value))
            }
        case .mostCommented:
            queryItems.append(URLQueryItem(name: "orderby", value: "comment_count"))
            queryItems.append(URLQueryItem(name: "order", value: "desc"))
            if let value = sortTimeRange.japaneseAsmrQueryValue {
                queryItems.append(URLQueryItem(name: "date", value: value))
            }
        default:
            break
        }
        components.queryItems = queryItems.isEmpty ? nil : queryItems
        guard let url = components.url else { throw ExternalSourceError.invalidResponse }
        let html = try await Self.requestHTML(url: url, makeRequest: makeHTMLRequest,
                                              session: session,
                                              usesSharedVerification: usesSharedVerification)
        let result = try JapaneseAsmrPageParser.parseListing(html: html, requestedPage: page)
        return ExternalSourcePage(items: try result.works.map { try makeWork(from: $0) }, page: page,
                                  pageSize: JapaneseAsmrPageParser.pageSize, totalPages: result.totalPages)
    }

    private func fetchHLSDuration(for url: URL, rawTrackKey: String) async -> Double? {
        if let cached = durationCache[rawTrackKey] { return cached }
        guard var request = try? ExternalSourceRequestFactory.makeGET(url) else { return nil }
        request.setValue(descriptor.baseURL.absoluteString, forHTTPHeaderField: "Referer")
        guard let (data, response) = try? await AppNetworkSessions.shared.current(session).data(for: request),
              let status = ExternalHTTPValidator.statusCode(response),
              (200..<300).contains(status),
              data.count <= ExternalHTTPValidator.maximumBodyBytes,
              let duration = JapaneseAsmrPageParser.parseHLSDuration(from: data) else {
            return nil
        }
        if durationCache.count > 128 { durationCache.removeAll() }
        durationCache[rawTrackKey] = duration
        return duration
    }

    private func probeMP3Metrics(for url: URL, rawTrackKey: String) async -> (size: Int?, duration: Double?) {
        let maxProbeBytes = 32_768
        guard var request = try? ExternalSourceRequestFactory.makeGET(url) else {
            return (nil, durationCache[rawTrackKey])
        }
        request.setValue(descriptor.baseURL.absoluteString, forHTTPHeaderField: "Referer")
        request.setValue("bytes=0-\(maxProbeBytes - 1)", forHTTPHeaderField: "Range")
        guard let (bytes, response) = try? await AppNetworkSessions.shared.current(session).bytes(for: request),
              let status = ExternalHTTPValidator.statusCode(response),
              status == 206 || status == 200 else {
            return (nil, durationCache[rawTrackKey])
        }
        var data = Data()
        data.reserveCapacity(maxProbeBytes)
        do {
            for try await byte in bytes {
                guard data.count < maxProbeBytes else { break }
                data.append(byte)
            }
        } catch {
            if data.isEmpty {
                return (nil, durationCache[rawTrackKey])
            }
        }
        guard !data.isEmpty else {
            return (nil, durationCache[rawTrackKey])
        }
        let rangeSize = ExternalHTTPValidator.header(response, name: "Content-Range").flatMap { raw -> Int? in
            guard let slash = raw.lastIndex(of: "/"),
                  let total = Int(raw[raw.index(after: slash)...].trimmingCharacters(in: .whitespacesAndNewlines)),
                  total > 0 else { return nil }
            return total
        }
        let fullLength = (status == 200 && response.expectedContentLength > 0 && response.expectedContentLength <= Int64(Int.max))
            ? Int(response.expectedContentLength) : nil
        let totalBytes = rangeSize ?? fullLength
        let estimated = durationCache[rawTrackKey]
            ?? MP3HeaderDurationParser.estimateDuration(from: data, sliceOffset: 0, totalFileBytes: totalBytes)
        if let estimated, estimated > 0 {
            if durationCache.count > 128 { durationCache.removeAll() }
            durationCache[rawTrackKey] = estimated
        }
        return (totalBytes, estimated)
    }

    private func probeSupportedDuration(for url: URL, formatHint: String, rawTrackKey: String) async -> Double? {
        if let cached = durationCache[rawTrackKey], cached > 0 {
            return cached
        }
        guard let activeSession = try? AppNetworkSessions.shared.current(session),
              let probed = await ExternalAudioDurationParser.probeDuration(
                  for: url,
                  fileExtension: formatHint,
                  fileSize: nil,
                  headers: ["Referer": descriptor.baseURL.absoluteString],
                  session: activeSession
              ),
              probed > 0 else {
            return nil
        }
        if durationCache.count > 128 { durationCache.removeAll() }
        durationCache[rawTrackKey] = probed
        return probed
    }

    private func fetchRichProducts(for rjs: [String], allowHTMLFallback: Bool = false) async -> [String: ExternalDLsiteRichProduct] {
        await withTaskGroup(of: (String, ExternalDLsiteRichProduct?).self) { group in
            var iterator = rjs.makeIterator()
            for _ in 0..<3 {
                if let rj = iterator.next() {
                    group.addTask { [dlsiteClient] in (rj, try? await dlsiteClient.richProduct(for: rj, allowHTMLFallback: allowHTMLFallback)) }
                }
            }
            var result: [String: ExternalDLsiteRichProduct] = [:]
            for await (rj, rich) in group {
                if let rich { result[rj] = rich }
                if let next = iterator.next() {
                    group.addTask { [dlsiteClient] in (next, try? await dlsiteClient.richProduct(for: next, allowHTMLFallback: allowHTMLFallback)) }
                }
            }
            return result
        }
    }

    private func mergeDLsiteMetadata(into work: Work,
                                     ajax: ExternalDLsiteProduct?,
                                     rich: ExternalDLsiteRichProduct?,
                                     durationSeconds: Int?,
                                     deferEnrichmentCompletion: Bool = false,
                                     marksCatalogEnriched: Bool = true) -> Work {
        let existing = work.externalMetadata
        let resolvedTitle = rich?.normalizedTitle ?? ajax?.name ?? work.title
        let resolvedCircle = rich?.normalizedCircleName ?? work.circleName
        let resolvedVAs = (rich?.voiceActorNames.isEmpty == false) ? (rich?.voiceActorNames ?? []) : (existing?.voiceActors ?? [])
        let resolvedGenres = (rich?.genreNames.isEmpty == false) ? (rich?.genreNames ?? []) : (existing?.genres ?? [])
        let resolvedAge = rich?.normalizedAgeRating ?? existing?.ageRating ?? Self.fallbackAgeRating(from: existing?.genres ?? [])
        let merged = ExternalWorkMetadata(
            price: ajax?.price ?? rich?.price ?? existing?.price,
            officialPrice: ajax?.officialPrice ?? rich?.officialPrice ?? existing?.officialPrice,
            isOnSale: ajax?.isSale ?? rich?.isSale ?? existing?.isOnSale ?? false,
            discountRate: ajax?.discountRate ?? rich?.discountRate ?? existing?.discountRate,
            rating: ajax?.rateAverage2dp ?? ajax?.rateAverage ?? rich?.rateAverage2dp ?? rich?.rateAverage ?? existing?.rating,
            ratingCount: ajax?.rateCount ?? rich?.rateCount ?? existing?.ratingCount,
            reviewCount: ajax?.reviewCount ?? rich?.reviewCount ?? existing?.reviewCount,
            salesCount: ajax?.dlCount ?? rich?.dlCount ?? existing?.salesCount,
            releaseDate: ajax?.registDate ?? rich?.registDate ?? existing?.releaseDate,
            publishedDate: existing?.publishedDate,
            updatedDate: existing?.updatedDate,
            sourceModifiedAt: existing?.sourceModifiedAt,
            genres: resolvedGenres,
            audioChapters: existing?.audioChapters ?? [],
            categories: existing?.categories ?? [],
            creators: existing?.creators ?? [],
            circleName: resolvedCircle,
            voiceActors: resolvedVAs,
            ageRating: resolvedAge,
            totalDurationSeconds: durationSeconds ?? existing?.totalDurationSeconds,
            hasCatalogEnrichment: !marksCatalogEnriched
                ? (existing?.hasCatalogEnrichment == true)
                : (deferEnrichmentCompletion
                    ? ((rich != nil && (ajax != nil || rich?.needsMetricsSupplement != true)) || durationSeconds != nil || existing?.hasCatalogEnrichment == true)
                    : (ajax != nil || rich != nil || durationSeconds != nil || existing?.hasCatalogEnrichment == true))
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
            circleName: resolvedCircle,
            sourceMount: mount
        ) else {
            var copy = work
            copy.externalMetadata = merged.hasContent ? merged : nil
            return copy
        }
        updated.isSourceDirectory = work.isSourceDirectory
        updated.externalMetadata = merged.hasContent ? merged : nil
        return updated
    }

    private static func fallbackAgeRating(from genres: [String]) -> String? {
        for tag in genres {
            let lower = tag.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if lower == "nsfw" || lower == "r-18g" || lower == "r18" { return "adult" }
            if lower == "r-15" || lower == "r15" { return "r15" }
            if lower == "sfw" { return "general" }
        }
        return nil
    }

    private func detail(for reference: SourceWorkRef) async throws -> JapaneseAsmrParsedWork {
        try Task.checkCancellation()
        let postID = try validate(reference)
        let requestGeneration = generation
        if let lastDetail, lastDetail.postID == postID { return lastDetail }
        if let pending = detailTasks[postID] {
            let value = try await pending.value
            try Task.checkCancellation()
            guard generation == requestGeneration else { throw CancellationError() }
            return value
        }
        let url = descriptor.baseURL.appendingPathComponent(String(postID), isDirectory: true)
        let session = session
        let makeHTMLRequest = makeHTMLRequest
        let usesSharedVerification = usesSharedVerification
        let task = Task {
            let html = try await Self.requestHTML(url: url, makeRequest: makeHTMLRequest,
                                                  session: session,
                                                  usesSharedVerification: usesSharedVerification)
            return try JapaneseAsmrPageParser.parseDetail(html: html, pageURL: url)
        }
        detailTasks[postID] = task
        defer { if generation == requestGeneration { detailTasks.removeValue(forKey: postID) } }
        let value = try await task.value
        try Task.checkCancellation()
        guard generation == requestGeneration else { throw CancellationError() }
        lastDetail = value
        return value
    }

    private func validate(_ reference: SourceWorkRef) throws -> Int {
        guard reference.descriptor == descriptor else { throw ExternalSourceError.providerUnavailable }
        let key = reference.rawWorkKey
        guard key.hasPrefix("post:"), let postID = Int(key.dropFirst(5)), postID > 0,
              key == "post:\(postID)" else { throw ExternalSourceError.workNotFound }
        return postID
    }

    private func makeWork(from post: JapaneseAsmrParsedWork) throws -> Work {
        // 页面图片 CDN 必须带 Referer；已验证的官方封面适配现有中性图片请求上下文。
        let cover = ExternalDLsiteArtwork.coverURL(catalogRJ: post.catalogRJ) ?? post.coverURL
        var work = try Work(id: 0, title: post.title, sourceId: post.catalogRJ,
                            sourceMount: SourceMountIdentity(
                                providerID: descriptor.providerID, instanceID: descriptor.instanceID,
                                rawWorkKey: "post:\(post.postID)", catalogRJ: post.catalogRJ,
                                sourcePageURL: post.pageURL, coverURL: cover,
                                displayTitle: post.title, sourceBadge: descriptor.badgeName))
        let metadata = ExternalWorkMetadata(publishedDate: post.publishedDate, updatedDate: post.updatedDate,
                                            sourceModifiedAt: post.modifiedAt, genres: post.tags,
                                            audioChapters: post.chapters)
        work.externalMetadata = metadata.hasContent || !post.chapters.isEmpty ? metadata : nil
        return work
    }

    private static func trackKey(postID: Int, index: Int? = nil) -> String {
        if let index { return "post:\(postID)/audio:\(index)" }
        return "post:\(postID)/audio:main"
    }

    private static func trackIndex(for rawTrackKey: String, postID: Int, count: Int) -> Int? {
        guard let slot = trackSlot(for: rawTrackKey, postID: postID),
              (0..<count).contains(slot) else { return nil }
        return slot
    }

    private static func trackSlot(for rawTrackKey: String, postID: Int) -> Int? {
        if rawTrackKey == trackKey(postID: postID) { return 0 }
        let prefix = "post:\(postID)/audio:"
        guard rawTrackKey.hasPrefix(prefix) else { return nil }
        let suffix = String(rawTrackKey.dropFirst(prefix.count))
        guard !suffix.isEmpty, suffix.utf8.allSatisfy({ (48...57).contains($0) }),
              let index = Int(suffix),
              index > 0 else { return nil }
        return index - 1
    }

    private static func requestHTML(url: URL,
                                    makeRequest: @Sendable (URL) async throws -> URLRequest,
                                    session: URLSession,
                                    usesSharedVerification: Bool) async throws -> String {
        if usesSharedVerification,
           let (data, response) = try await JapaneseAsmrVerificationSession.shared
               .performOriginGETIfPreferred(url: url, accept: "text/html") {
            if isCloudflareChallengeResponse(data: data, response: response) {
                await JapaneseAsmrVerificationSession.shared.invalidateWebKitFallback()
                throw ExternalSourceError.browserVerificationRequired(sourcePageURL: url)
            }
            return try validateHTMLResponse(data: data, response: response, requestedURL: url)
        }
        let request = try await makeRequest(url)
        guard let requestURL = request.url else { throw ExternalSourceError.invalidResponse }
        let (bytes, response) = try await AppNetworkSessions.shared.current(session)
            .bytes(for: request, delegate: JapaneseAsmrHTMLRedirectDelegate())
        guard let finalURL = response.url, JapaneseAsmrVerificationSession.isSamePage(requestURL, finalURL) else {
            throw ExternalSourceError.invalidResponse
        }
        if CloudflareBrowserChallenge.isRequired(response: response) {
            return try await fallbackAfterChallenge(url: requestURL, usesSharedVerification: usesSharedVerification)
        }
        try ExternalHTTPValidator.validate(response, expectedContentTypePrefix: "text/html")
        guard response.expectedContentLength <= Int64(ExternalHTTPValidator.maximumBodyBytes) else {
            throw ExternalSourceError.invalidResponse
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < ExternalHTTPValidator.maximumBodyBytes else { throw ExternalSourceError.invalidResponse }
            data.append(byte)
        }
        try Task.checkCancellation()
        if isCloudflareChallengeResponse(data: data, response: response) {
            return try await fallbackAfterChallenge(url: requestURL, usesSharedVerification: usesSharedVerification)
        }
        return try validateHTMLResponse(data: data, response: response, requestedURL: requestURL)
    }

    private static func fallbackAfterChallenge(url: URL, usesSharedVerification: Bool) async throws -> String {
        if usesSharedVerification,
           let (data, response) = try await JapaneseAsmrVerificationSession.shared
               .performWebKitFallbackIfVerified(url: url, accept: "text/html") {
            if isCloudflareChallengeResponse(data: data, response: response) {
                await JapaneseAsmrVerificationSession.shared.invalidateWebKitFallback()
                throw ExternalSourceError.browserVerificationRequired(sourcePageURL: url)
            }
            return try validateHTMLResponse(data: data, response: response, requestedURL: url)
        }
        throw ExternalSourceError.browserVerificationRequired(sourcePageURL: url)
    }

    private static func isCloudflareChallengeResponse(data: Data, response: URLResponse) -> Bool {
        if CloudflareBrowserChallenge.isRequired(response: response) { return true }
        guard let html = String(data: data, encoding: .utf8) else { return false }
        return CloudflareBrowserChallenge.isRequired(response: response, html: html)
    }

    private static func validateHTMLResponse(data: Data, response: URLResponse, requestedURL: URL) throws -> String {
        guard let finalURL = response.url, JapaneseAsmrVerificationSession.isSamePage(requestedURL, finalURL) else {
            throw ExternalSourceError.invalidResponse
        }
        if CloudflareBrowserChallenge.isRequired(response: response) {
            throw ExternalSourceError.browserVerificationRequired(sourcePageURL: requestedURL)
        }
        try ExternalHTTPValidator.validate(response, expectedContentTypePrefix: "text/html")
        guard data.count <= ExternalHTTPValidator.maximumBodyBytes else {
            throw ExternalSourceError.invalidResponse
        }
        let html = try ExternalHTTPValidator.decodeText(data)
        if CloudflareBrowserChallenge.isRequired(response: response, html: html) {
            throw ExternalSourceError.browserVerificationRequired(sourcePageURL: requestedURL)
        }
        return html
    }
}
