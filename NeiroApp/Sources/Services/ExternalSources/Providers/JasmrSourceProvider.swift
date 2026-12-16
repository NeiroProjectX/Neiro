import Foundation

/// `jasmr.net` 适配器：公开 REST 搜索与详情接口（含中文/日文/英文三语元数据与时间轴章节），
/// 无登录/CF 验证要求；新作品为 `.m4a`/`.mp3`，早期 `.mp4` 作品统一走纯音频流式播放，不渲染视频界面。
actor JasmrSourceProvider: ExternalSourceProvider {
    nonisolated let descriptor: ExternalSourceDescriptor
    nonisolated var requiresListMetadataEnrichment: Bool { true }
    nonisolated var supportsBatchMetadataEnrichment: Bool { true }

    private let session: URLSession
    private let dlsiteClient: ExternalDLsiteMetadataClient
    private var detailCache: [String: JasmrParsedItem] = [:]

    init(session: URLSession? = nil, catalogSession: URLSession? = nil) {
        var capabilities = SourceCapabilities.readOnlyExternal
        capabilities.supportsProgressiveDownload = true
        capabilities.supportsByteRangeCache = false
        capabilities.supportsAudioEffects = false
        capabilities.requiresPerPlaybackMediaResolution = true
        capabilities.requiresCustomMediaHeaders = true
        self.descriptor = ExternalSourceDescriptor(
            providerID: ExternalSourceID.jasmrProvider,
            instanceID: ExternalSourceID.jasmrInstance,
            displayName: "JASMR",
            badgeName: "JASMR",
            baseURL: JasmrPageParser.baseURL,
            capabilities: capabilities
        )
        let resolvedSession = session ?? ExternalSourceRequestFactory.makeSession()
        self.session = resolvedSession
        self.dlsiteClient = (session == nil && catalogSession == nil)
            ? ExternalDLsiteMetadataClient.shared
            : ExternalDLsiteMetadataClient(session: catalogSession ?? resolvedSession)
    }

    func browse(page: Int, pageSize: Int) async throws -> ExternalSourcePage<Work> {
        try await list(ExternalSourceListRequest(page: page, pageSize: pageSize))
    }

    func search(keyword: String, page: Int, pageSize: Int) async throws -> ExternalSourcePage<Work> {
        try await list(ExternalSourceListRequest(keyword: keyword, page: page, pageSize: pageSize))
    }

    func list(_ request: ExternalSourceListRequest) async throws -> ExternalSourcePage<Work> {
        guard request.page > 0, (1...100).contains(request.pageSize), request.directory == nil else {
            throw ExternalSourceError.invalidResponse
        }
        guard request.category == nil, request.entity == nil,
              request.archiveMonth == nil, request.sortTimeRange == .all else {
            throw ExternalSourceError.unsupportedFilter
        }
        guard let sortParam = Self.apiSortValue(for: request.sortOrder) else {
            throw ExternalSourceError.unsupportedFilter
        }
        let filters = request.jasmrFilters ?? .defaultFilter
        guard filters.includeAllAges || filters.includeR15 || filters.includeR18 else {
            throw ExternalSourceError.unsupportedFilter
        }
        if filters.maxDurationMinutes < ExternalJasmrFilterOptions.unlimitedMaxDurationMinutes,
           filters.minDurationMinutes > filters.maxDurationMinutes {
            throw ExternalSourceError.unsupportedFilter
        }
        let trimmedKeyword = request.keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedKeyword.utf8.count <= 2_048,
              trimmedKeyword.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw ExternalSourceError.invalidResponse
        }

        let url = try buildSearchURL(
            keyword: trimmedKeyword.isEmpty ? nil : trimmedKeyword,
            sortParam: sortParam,
            filters: filters,
            page: request.page,
            pageSize: request.pageSize
        )
        let data = try await fetchJSONData(from: url)
        let parsedPage = try JasmrPageParser.parseSearchPage(data: data)
        let works = try parsedPage.items.map { try makeWork(from: $0) }
        return ExternalSourcePage(
            items: works,
            page: request.page,
            pageSize: request.pageSize,
            totalCount: parsedPage.totalCount
        )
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
            guard let mount = work.sourceMount, mount.belongs(to: descriptor),
                  let rj = mount.catalogRJ, let ajax = ajaxMap[rj] else {
                return work
            }
            return mergeHybridMetadata(
                into: work,
                ajax: ajax,
                rich: nil,
                deferEnrichmentCompletion: false,
                marksCatalogEnriched: false
            )
        }
    }

    /// 列表批量丰富：用 DLsite 补齐封面/评分/销量/售价/发售日与缺失标签，保留 JASMR 三语标题与章节。
    func enrichWorks(_ works: [Work]) async -> [Work] {
        let rjs = catalogRJs(in: works)
        guard !rjs.isEmpty else { return works }

        let ajaxMap = (try? await dlsiteClient.products(for: Array(rjs.prefix(100)))) ?? [:]
        let richMap = await fetchRichProducts(for: rjs, allowHTMLFallback: false)
        let isCooldownActive = await dlsiteClient.isCooldownActive

        return works.map { work in
            guard let mount = work.sourceMount, mount.belongs(to: descriptor),
                  let rj = mount.catalogRJ else {
                return work
            }
            return mergeHybridMetadata(
                into: work,
                ajax: ajaxMap[rj],
                rich: richMap[rj],
                deferEnrichmentCompletion: (richMap[rj] == nil || (ajaxMap[rj] == nil && richMap[rj]?.needsMetricsSupplement == true)) && isCooldownActive
            )
        }
    }

    private func catalogRJs(in works: [Work]) -> [String] {
        Array(Set(works.compactMap { work -> String? in
            guard work.sourceMount?.belongs(to: descriptor) == true else { return nil }
            return work.sourceMount?.catalogRJ
        })).sorted()
    }

    func fetchWork(ref: SourceWorkRef) async throws -> Work {
        guard ref.descriptor == descriptor, !ref.rawWorkKey.isEmpty else {
            throw ExternalSourceError.providerUnavailable
        }
        let detail = try await fetchDetailItem(rawWorkKey: ref.rawWorkKey, useCache: true)
        if detail.earlyAccessLocked || (detail.status != nil && detail.status != "approved") {
            throw ExternalSourceError.accessRestricted(requirement: .membership, sourcePageURL: detail.pageURL)
        }
        guard detail.mediaURL != nil else {
            throw ExternalSourceError.mediaNotFound
        }

        let baseWork = try makeWork(from: detail)
        guard let rj = detail.catalogRJ else {
            return baseWork
        }
        async let ajaxTask = try? dlsiteClient.products(for: [rj])
        async let richTask = try? dlsiteClient.richProduct(for: rj)
        let ajaxMap = await ajaxTask
        let ajax = ajaxMap?[rj]
        let rich = await richTask
        return mergeHybridMetadata(into: baseWork, ajax: ajax, rich: rich)
    }

    func fetchTracks(ref: SourceWorkRef) async throws -> [TrackNode] {
        guard ref.descriptor == descriptor, !ref.rawWorkKey.isEmpty else {
            throw ExternalSourceError.providerUnavailable
        }
        let detail = try await fetchDetailItem(rawWorkKey: ref.rawWorkKey, useCache: true)
        if detail.earlyAccessLocked || (detail.status != nil && detail.status != "approved") {
            throw ExternalSourceError.accessRestricted(requirement: .membership, sourcePageURL: detail.pageURL)
        }
        guard detail.mediaURL != nil else {
            throw ExternalSourceError.mediaNotFound
        }
        let trackTitle = detail.defaultVariant.title.isEmpty
            ? (detail.catalogRJ ?? detail.rawWorkKey)
            : detail.defaultVariant.title
        let trackKey = Self.trackKey(for: detail.rawWorkKey)
        let node = try TrackNode(
            type: .audio,
            title: trackTitle,
            hash: trackKey,
            workTitle: trackTitle,
            duration: detail.durationSeconds.map(Double.init),
            sourceTrackMount: SourceTrackMount(rawTrackKey: trackKey),
            formatHint: detail.mediaFormatHint
        )
        return [node]
    }

    func resolveMedia(track reference: SourceTrackRef) async throws -> ResolvedExternalMedia {
        guard reference.work.descriptor == descriptor,
              reference.rawTrackKey == Self.trackKey(for: reference.work.rawWorkKey) else {
            throw ExternalSourceError.providerUnavailable
        }
        let detail = try await fetchDetailItem(rawWorkKey: reference.work.rawWorkKey, useCache: false)
        if detail.earlyAccessLocked || (detail.status != nil && detail.status != "approved") {
            throw ExternalSourceError.accessRestricted(requirement: .membership, sourcePageURL: detail.pageURL)
        }
        guard let mediaURL = detail.mediaURL else {
            throw ExternalSourceError.mediaNotFound
        }
        return ResolvedExternalMedia(
            url: mediaURL,
            headers: ["Referer": "https://www.jasmr.net/zh/"],
            userAgent: ExternalSourceRequestFactory.userAgent,
            kind: .progressiveAudio,
            supportsByteRangeCache: false,
            supportsAudioEffects: false,
            expiresAt: nil
        )
    }

    func invalidateDirectoryCache() async {
        detailCache.removeAll()
        if dlsiteClient !== ExternalDLsiteMetadataClient.shared {
            await dlsiteClient.invalidateCache()
        }
    }

    // MARK: - 内部请求与融合映射

    private static func trackKey(for rawWorkKey: String) -> String {
        "jasmr:\(rawWorkKey)/audio:main"
    }

    private static func apiSortValue(for sortOrder: ExternalSourceSortOrder) -> String? {
        switch sortOrder {
        case .latest: return "dateDescending"
        case .mostViewed: return "viewsDescending"
        case .topRated: return "likesDescending"
        case .relevance: return "relevanceDescending"
        default: return nil
        }
    }

    private func buildSearchURL(keyword: String?,
                                sortParam: String,
                                filters: ExternalJasmrFilterOptions,
                                page: Int,
                                pageSize: Int) throws -> URL {
        var components = URLComponents(url: descriptor.baseURL.appendingPathComponent("api/v1/search"),
                                       resolvingAgainstBaseURL: false)!
        var items = [
            URLQueryItem(name: "page", value: String(page - 1)),
            URLQueryItem(name: "limit", value: String(pageSize)),
            URLQueryItem(name: "r18", value: filters.includeR18 ? "true" : "false"),
            URLQueryItem(name: "r15", value: filters.includeR15 ? "true" : "false"),
            URLQueryItem(name: "all", value: filters.includeAllAges ? "true" : "false"),
            URLQueryItem(name: "type", value: "video"),
            URLQueryItem(name: "date", value: filters.uploadDate.rawValue),
            URLQueryItem(name: "min", value: String(filters.minDurationMinutes)),
            URLQueryItem(name: "max", value: String(filters.maxDurationMinutes)),
            URLQueryItem(name: "tracks", value: filters.searchTracks ? "true" : "false"),
            URLQueryItem(name: "exclude", value: ""),
            URLQueryItem(name: "sort", value: sortParam)
        ]
        if let keyword, !keyword.isEmpty {
            items.append(URLQueryItem(name: "search", value: keyword))
        }
        components.queryItems = items
        guard let url = components.url else { throw ExternalSourceError.invalidResponse }
        return url
    }

    private func fetchDetailItem(rawWorkKey: String, useCache: Bool) async throws -> JasmrParsedItem {
        if useCache, let cached = detailCache[rawWorkKey] {
            return cached
        }
        var components = URLComponents(url: descriptor.baseURL.appendingPathComponent("api/v1/videos"),
                                       resolvingAgainstBaseURL: false)!
        if rawWorkKey.hasPrefix("id:") {
            let numericID = String(rawWorkKey.dropFirst(3))
            guard Int(numericID) != nil else { throw ExternalSourceError.workNotFound }
            components.queryItems = [URLQueryItem(name: "id", value: numericID)]
        } else {
            guard ExternalRJPattern.normalized(rawWorkKey) != nil else {
                throw ExternalSourceError.workNotFound
            }
            components.queryItems = [URLQueryItem(name: "code", value: rawWorkKey)]
        }
        guard let url = components.url else { throw ExternalSourceError.invalidResponse }
        let data = try await fetchJSONData(from: url)
        let parsed = try JasmrPageParser.parseDetail(data: data)
        if detailCache.count >= 128 { detailCache.removeAll() }
        detailCache[rawWorkKey] = parsed
        return parsed
    }

    private func fetchJSONData(from url: URL) async throws -> Data {
        var request = try ExternalSourceRequestFactory.makeGET(url, accept: "application/json")
        request.setValue("https://www.jasmr.net/zh/", forHTTPHeaderField: "Referer")
        let (bytes, response) = try await AppNetworkSessions.shared.current(session).bytes(for: request)
        try ExternalHTTPValidator.validate(response, expectedContentTypePrefix: "application/json")
        guard response.expectedContentLength <= Int64(ExternalHTTPValidator.maximumBodyBytes) else {
            throw ExternalSourceError.invalidResponse
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < ExternalHTTPValidator.maximumBodyBytes else {
                throw ExternalSourceError.invalidResponse
            }
            data.append(byte)
        }
        try Task.checkCancellation()
        return data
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

    private func makeWork(from item: JasmrParsedItem) throws -> Work {
        let preferred = item.defaultVariant
        let cover = ExternalDLsiteArtwork.coverURL(catalogRJ: item.catalogRJ) ?? item.siteCoverURL
        let mount = SourceMountIdentity(
            providerID: descriptor.providerID,
            instanceID: descriptor.instanceID,
            rawWorkKey: item.rawWorkKey,
            catalogRJ: item.catalogRJ,
            sourcePageURL: item.pageURL,
            coverURL: cover,
            displayTitle: preferred.title,
            sourceBadge: descriptor.badgeName
        )
        var work = try Work(
            id: 0,
            title: preferred.title,
            sourceId: item.catalogRJ,
            duration: item.durationSeconds.map(Double.init),
            circleName: preferred.circleName,
            sourceMount: mount
        )
        let metadata = ExternalWorkMetadata(
            genres: preferred.genres,
            audioChapters: preferred.audioChapters,
            circleName: preferred.circleName,
            voiceActors: preferred.voiceActors,
            ageRating: item.ageRating,
            totalDurationSeconds: item.durationSeconds,
            localizedVariants: item.localizedVariants
        )
        work.externalMetadata = (metadata.hasContent || !preferred.audioChapters.isEmpty) ? metadata : nil
        return work
    }

    private func mergeHybridMetadata(into work: Work,
                                     ajax: ExternalDLsiteProduct?,
                                     rich: ExternalDLsiteRichProduct?,
                                     deferEnrichmentCompletion: Bool = false,
                                     marksCatalogEnriched: Bool = true) -> Work {
        let existing = work.externalMetadata
        let existingVariants = existing?.localizedVariants ?? [:]
        var mergedVariants: [ExternalSourceContentLanguage: ExternalLocalizedVariant] = [:]

        for lang in ExternalSourceContentLanguage.allCases {
            guard let baseVariant = existingVariants[lang] else { continue }
            let dlsiteCircle = rich?.normalizedCircleName ?? baseVariant.circleName
            let dlsiteVAs = (rich?.voiceActorNames.isEmpty == false) ? (rich?.voiceActorNames ?? []) : baseVariant.voiceActors
            let resolvedVAs = baseVariant.voiceActors.isEmpty ? dlsiteVAs : unionUnique(baseVariant.voiceActors, dlsiteVAs)

            let resolvedTitle: String
            if lang == .japanese,
               let jpTitle = rich?.normalizedTitle ?? ajax?.name,
               !jpTitle.isEmpty,
               (baseVariant.title.isEmpty || baseVariant.title == work.sourceMount?.catalogRJ) {
                resolvedTitle = jpTitle
            } else {
                resolvedTitle = baseVariant.title
            }

            let resolvedGenres: [String]
            if baseVariant.genres.isEmpty, let dlGenres = rich?.genreNames, !dlGenres.isEmpty {
                resolvedGenres = dlGenres
            } else if lang == .japanese, let dlGenres = rich?.genreNames, !dlGenres.isEmpty {
                resolvedGenres = unionUnique(baseVariant.genres, dlGenres)
            } else {
                resolvedGenres = baseVariant.genres
            }

            mergedVariants[lang] = ExternalLocalizedVariant(
                language: lang,
                title: resolvedTitle,
                genres: resolvedGenres,
                audioChapters: baseVariant.audioChapters,
                circleName: dlsiteCircle,
                voiceActors: resolvedVAs
            )
        }

        let activeDefault = mergedVariants[.chinese] ?? mergedVariants[.japanese] ?? mergedVariants[.english]
        let defaultTitle = activeDefault?.title ?? work.title
        let defaultCircle = activeDefault?.circleName ?? rich?.normalizedCircleName ?? existing?.circleName ?? work.circleName
        let defaultVAs = (activeDefault?.voiceActors.isEmpty == false)
            ? (activeDefault?.voiceActors ?? [])
            : ((rich?.voiceActorNames.isEmpty == false) ? (rich?.voiceActorNames ?? []) : (existing?.voiceActors ?? []))
        let defaultGenres = (activeDefault?.genres.isEmpty == false)
            ? (activeDefault?.genres ?? [])
            : ((rich?.genreNames.isEmpty == false) ? (rich?.genreNames ?? []) : (existing?.genres ?? []))
        let resolvedAge = existing?.ageRating ?? rich?.normalizedAgeRating

        let mergedMeta = ExternalWorkMetadata(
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
            genres: defaultGenres,
            audioChapters: activeDefault?.audioChapters ?? existing?.audioChapters ?? [],
            categories: existing?.categories ?? [],
            creators: existing?.creators ?? [],
            circleName: defaultCircle,
            voiceActors: defaultVAs,
            ageRating: resolvedAge,
            totalDurationSeconds: existing?.totalDurationSeconds,
            hasCatalogEnrichment: !marksCatalogEnriched
                ? (existing?.hasCatalogEnrichment == true)
                : (deferEnrichmentCompletion
                    ? ((rich != nil && (ajax != nil || rich?.needsMetricsSupplement != true)) || existing?.hasCatalogEnrichment == true)
                    : (ajax != nil || rich != nil || existing?.hasCatalogEnrichment == true)),
            localizedVariants: mergedVariants
        )

        let updatedMount = work.sourceMount.map {
            SourceMountIdentity(
                providerID: $0.providerID,
                instanceID: $0.instanceID,
                rawWorkKey: $0.rawWorkKey,
                catalogRJ: $0.catalogRJ,
                sourcePageURL: $0.sourcePageURL,
                coverURL: $0.coverURL ?? rich?.normalizedCoverURL ?? ExternalDLsiteArtwork.coverURL(catalogRJ: $0.catalogRJ),
                displayTitle: defaultTitle.isEmpty ? $0.displayTitle : defaultTitle,
                sourceBadge: $0.sourceBadge
            )
        }
        guard var updated = try? Work(
            id: work.id,
            title: defaultTitle,
            sourceId: work.sourceId,
            sourceType: work.sourceType,
            sourceUrl: work.sourceUrl,
            duration: work.duration.map(Double.init),
            otherLanguageEditions: work.otherLanguageEditions,
            circleName: defaultCircle,
            sourceMount: updatedMount
        ) else {
            var copy = work
            copy.externalMetadata = mergedMeta.hasContent ? mergedMeta : nil
            return copy
        }
        updated.isSourceDirectory = work.isSourceDirectory
        updated.externalMetadata = mergedMeta.hasContent ? mergedMeta : nil
        return updated
    }

    private func unionUnique(_ primary: [String], _ secondary: [String]) -> [String] {
        var result = primary
        for item in secondary where !result.contains(item) {
            result.append(item)
        }
        return result
    }
}
