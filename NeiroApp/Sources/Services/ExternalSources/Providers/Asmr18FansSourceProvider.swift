import Foundation

/// WordPress 元数据与主题播放器共同组成一个独立来源；不把 WP 实体 ID 写入主站模型。
struct Asmr18FansSourceProvider: ExternalSourceProvider {
    let descriptor: ExternalSourceDescriptor
    var requiresListMetadataEnrichment: Bool { true }
    var supportsBatchMetadataEnrichment: Bool { true }

    private let session: URLSession
    private let client: Asmr18FansClient
    private let catalog: ExternalDLsiteMetadataClient
    private let durationCache = Asmr18FansDurationCache()

    init(session: URLSession? = nil) {
        var capabilities = SourceCapabilities.readOnlyExternal
        capabilities.supportsProgressiveDownload = false
        capabilities.requiresPerPlaybackMediaResolution = true
        capabilities.canNavigateEntities = true
        descriptor = ExternalSourceDescriptor(
            providerID: ExternalSourceID.asmr18FansProvider,
            instanceID: ExternalSourceID.asmr18FansInstance,
            displayName: "ASMR18Fans", badgeName: "ASMR18Fans",
            baseURL: Asmr18FansClient.baseURL, capabilities: capabilities)
        let resolved = session ?? ExternalSourceRequestFactory.makeSession()
        self.session = resolved
        client = Asmr18FansClient(session: resolved)
        catalog = session == nil
            ? ExternalDLsiteMetadataClient.shared
            : ExternalDLsiteMetadataClient(session: resolved)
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
        guard request.sortOrder == .latest || request.category == nil else {
            throw ExternalSourceError.unsupportedFilter
        }
        let keyword = request.keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard keyword.utf8.count <= 2_048, keyword.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw ExternalSourceError.invalidResponse
        }
        if let category = request.category { try validate(category, allowed: [.category]) }
        if let entity = request.entity { try validate(entity, allowed: [.cv, .circle]) }
        if let category = request.category {
            let categories = try await fetchCategories()
            guard categories.contains(where: { $0.termID == category.termID && $0.slug == category.slug }) else {
                throw ExternalSourceError.malformedResponse(endpoint: "ASMR18Fans categories", field: "selected category")
            }
        }
        let entity = request.entity.map { (taxonomy: $0.taxonomy, id: $0.termID) }
        let page = try await client.list(keyword: keyword, categoryID: request.category?.termID, entity: entity,
                                         sortOrder: request.sortOrder,
                                         page: request.page, pageSize: request.pageSize)
        return ExternalSourcePage(items: try page.works.map { try makeWork($0) },
                                  page: request.page, pageSize: request.pageSize, totalCount: page.totalCount)
    }

    func fetchCategories() async throws -> [SourceEntityRef] {
        let terms = try await client.categories()
        return try terms.map { try entity($0, taxonomy: .category) }
    }

    func browse(inDirectory rawWorkKey: String, page: Int, pageSize: Int) async throws -> ExternalSourcePage<Work> {
        throw ExternalSourceError.invalidResponse
    }

    func fetchWork(ref: SourceWorkRef) async throws -> Work {
        let postID = try validate(ref)
        let detail = try await client.detail(postID: postID)
        var work = try makeWork(detail.work, playback: detail.playback)
        guard let rj = work.sourceMount?.catalogRJ,
              ExternalRJPattern.normalized(rj) == rj,
              Int(rj.dropFirst(2)) != nil else {
            return work
        }
        async let ajaxTask = try? catalog.products(for: [rj])
        async let richTask = try? catalog.richProduct(for: rj)
        let ajax = (await ajaxTask)?[rj]
        let rich = await richTask
        let resolvedDuration = await resolvedTrackDurationSeconds(media: detail.playback.media)
        work = mergeDLsiteMetadata(into: work, ajax: ajax, rich: rich, durationSeconds: resolvedDuration)
        return work
    }

    func enrichCatalogBatchMetrics(_ works: [Work]) async -> [Work] {
        let rjs = catalogRJs(in: works)
        guard !rjs.isEmpty else { return works }
        var ajaxMap: [String: ExternalDLsiteProduct] = [:]
        for start in stride(from: 0, to: rjs.count, by: 100) {
            let chunk = Array(rjs[start..<min(start + 100, rjs.count)])
            if let fetched = try? await catalog.products(for: chunk) {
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
        let ajaxMap = (try? await catalog.products(for: Array(rjs.prefix(100)))) ?? [:]
        let richMap = await fetchRichProducts(for: rjs, allowHTMLFallback: false)
        let isCooldownActive = await catalog.isCooldownActive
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
        let detail = try await client.detail(postID: validate(ref))
        return try detail.playback.media.map { media in
            try TrackNode(type: .audio, title: media.title, hash: media.rawTrackKey, duration: media.duration,
                          sourceTrackMount: SourceTrackMount(rawTrackKey: media.rawTrackKey),
                          formatHint: "aac")
        }
    }

    func enrichTracks(_ tracks: [TrackNode], ref: SourceWorkRef) async -> [TrackNode] {
        guard let postID = try? validate(ref), !tracks.isEmpty else { return tracks }
        let needsDuration = tracks.contains { $0.isAudio && ($0.duration ?? 0) <= 0 }
        guard needsDuration, let detail = try? await client.detail(postID: postID) else { return tracks }
        var durationsByKey: [String: Double] = [:]
        for media in detail.playback.media {
            if let existing = media.duration, existing > 0 {
                durationsByKey[media.rawTrackKey] = existing
            } else if let cached = await durationCache.duration(for: media.rawTrackKey) {
                durationsByKey[media.rawTrackKey] = cached
            } else if let resolved = await resolvePlaylistTarget(for: media),
                      let fetched = await fetchHLSDuration(for: resolved.url, rawTrackKey: media.rawTrackKey, referer: resolved.referer) {
                durationsByKey[media.rawTrackKey] = fetched
            }
        }
        guard !durationsByKey.isEmpty else { return tracks }
        return tracks.map { node in
            guard let key = node.sourceTrackMount?.rawTrackKey,
                  let dur = durationsByKey[key] else { return node }
            return (try? TrackNode(
                type: node.type, title: node.title, hash: node.hash, work: node.work,
                workTitle: node.workTitle, mediaStreamUrl: node.mediaStreamUrl,
                mediaDownloadUrl: node.mediaDownloadUrl, size: node.size, duration: dur,
                children: node.children, sourceTrackMount: node.sourceTrackMount,
                sourceModifiedAt: node.sourceModifiedAt, formatHint: node.formatHint ?? "aac"
            )) ?? node
        }
    }

    func resolveMedia(track: SourceTrackRef) async throws -> ResolvedExternalMedia {
        let postID = try validate(track.work)
        guard track.rawTrackKey.hasPrefix("post:\(postID)/media:") else { throw ExternalSourceError.mediaNotFound }
        let detail = try await client.detail(postID: postID)
        guard let media = Asmr18FansPageParser.compatibleMediaMatch(for: track.rawTrackKey, in: detail.playback.media) else {
            throw ExternalSourceError.mediaNotFound
        }
        switch media.source {
        case .direct(let url):
            return ResolvedExternalMedia(
                url: url,
                headers: [:],
                userAgent: ExternalSourceRequestFactory.userAgent,
                kind: .hls,
                supportsByteRangeCache: false,
                supportsAudioEffects: false,
                expiresAt: nil
            )
        case .signedPlayAPI(let apiURL, let contentID, let filePath, let referer):
            let resolved = try await client.resolveSignedMediaURL(
                apiURL: apiURL,
                contentID: contentID,
                filePath: filePath,
                referer: referer
            )
            return ResolvedExternalMedia(
                url: resolved.url,
                headers: ["Referer": referer.absoluteString],
                userAgent: ExternalSourceRequestFactory.userAgent,
                kind: .hls,
                supportsByteRangeCache: false,
                supportsAudioEffects: false,
                expiresAt: resolved.expiresAt
            )
        }
    }

    func invalidateDirectoryCache() async {
        await client.invalidateCache()
        if catalog !== ExternalDLsiteMetadataClient.shared {
            await catalog.invalidateCache()
        }
        await durationCache.invalidateAll()
    }

    private func validate(_ ref: SourceWorkRef) throws -> Int {
        guard ref.descriptor == descriptor else { throw ExternalSourceError.providerUnavailable }
        guard ref.rawWorkKey.hasPrefix("post:"), let id = Int(ref.rawWorkKey.dropFirst(5)), id > 0,
              ref.rawWorkKey == "post:\(id)" else { throw ExternalSourceError.workNotFound }
        return id
    }

    private func validate(_ ref: SourceEntityRef, allowed: Set<ExternalSourceTaxonomy>) throws {
        guard ref.descriptor == descriptor else { throw ExternalSourceError.providerUnavailable }
        guard ref.termID > 0, allowed.contains(ref.taxonomy) else { throw ExternalSourceError.invalidResponse }
    }

    private func entity(_ term: Asmr18FansTerm, taxonomy: ExternalSourceTaxonomy) throws -> SourceEntityRef {
        SourceEntityRef(descriptor: descriptor, taxonomy: taxonomy, termID: term.id,
                        name: try Asmr18FansPageParser.plainText(term.name), slug: term.slug)
    }

    private func makeWork(_ info: Asmr18FansWorkInfo, playback: Asmr18FansParsedDetail? = nil) throws -> Work {
        let post = info.post
        let title = try Asmr18FansPageParser.plainText(post.title.rendered)
        let catalogRJ = ExternalRJPattern.normalized(post.slug)
        let cover = playback?.coverURL ?? ExternalDLsiteArtwork.coverURL(catalogRJ: catalogRJ)
        let categories = try info.categories.map { try entity($0, taxonomy: .category) }
        let voices = try info.voices.map { try entity($0, taxonomy: .cv) }
        let circles = try info.circles.map { try entity($0, taxonomy: .circle) }
        var work = try Work(id: 0, title: title, sourceId: catalogRJ, sourceUrl: post.link.absoluteString,
                            circleName: circles.isEmpty ? nil : circles.map(\.name).joined(separator: " / "),
                            sourceMount: SourceMountIdentity(
                                providerID: descriptor.providerID, instanceID: descriptor.instanceID,
                                rawWorkKey: "post:\(post.id)", catalogRJ: catalogRJ,
                                sourcePageURL: post.link, coverURL: cover,
                                displayTitle: title, sourceBadge: descriptor.badgeName))
        let publishedAt = try post.publishedDate()
        let modifiedAt = try post.modifiedDate()
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        var seenGenres = Set<String>()
        let genres = try info.tags.map { try Asmr18FansPageParser.plainText($0.name) }
            .filter { seenGenres.insert($0).inserted }
        work.externalMetadata = ExternalWorkMetadata(
            publishedDate: publishedAt.map { formatter.string(from: $0) },
            updatedDate: modifiedAt.map { formatter.string(from: $0) },
            sourceModifiedAt: modifiedAt, genres: genres, audioChapters: playback?.chapters ?? [],
            categories: categories, creators: voices + circles)
        return work
    }

    private func fetchRichProducts(for rjs: [String], allowHTMLFallback: Bool = false) async -> [String: ExternalDLsiteRichProduct] {
        await withTaskGroup(of: (String, ExternalDLsiteRichProduct?).self) { group in
            var iterator = rjs.makeIterator()
            for _ in 0..<3 {
                if let rj = iterator.next() {
                    group.addTask { [catalog] in (rj, try? await catalog.richProduct(for: rj, allowHTMLFallback: allowHTMLFallback)) }
                }
            }
            var result: [String: ExternalDLsiteRichProduct] = [:]
            for await (rj, rich) in group {
                if let rich { result[rj] = rich }
                if let next = iterator.next() {
                    group.addTask { [catalog] in (next, try? await catalog.richProduct(for: next, allowHTMLFallback: allowHTMLFallback)) }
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
        let circleNames = existing?.creators.filter { $0.taxonomy == .circle }.map(\.name) ?? []
        let vaNames = existing?.creators.filter { $0.taxonomy == .cv }.map(\.name) ?? []
        let resolvedCircle = rich?.normalizedCircleName ?? (circleNames.isEmpty ? work.circleName : circleNames.joined(separator: " / "))
        let resolvedVAs = (rich?.voiceActorNames.isEmpty == false) ? (rich?.voiceActorNames ?? []) : vaNames
        let resolvedGenres = (rich?.genreNames.isEmpty == false) ? (rich?.genreNames ?? []) : (existing?.genres ?? [])
        let fallbackAge: String? = (existing?.categories.contains(where: { $0.slug == "allages" }) == true) ? "全年龄" : nil
        let resolvedAge = rich?.normalizedAgeRating ?? existing?.ageRating ?? fallbackAge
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
                    ? ((rich != nil && (ajax != nil || rich?.needsMetricsSupplement != true)) || existing?.hasCatalogEnrichment == true)
                    : (ajax != nil || rich != nil || existing?.hasCatalogEnrichment == true))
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

    private func resolvedTrackDurationSeconds(media: [Asmr18FansParsedMedia]) async -> Int? {
        guard !media.isEmpty else { return nil }
        var total = 0.0
        for item in media {
            let resolvedDuration: Double?
            if let existing = item.duration, existing > 0 {
                resolvedDuration = existing
            } else if let cached = await durationCache.duration(for: item.rawTrackKey), cached > 0 {
                resolvedDuration = cached
            } else if let resolved = await resolvePlaylistTarget(for: item),
                      let fetched = await fetchHLSDuration(for: resolved.url, rawTrackKey: item.rawTrackKey, referer: resolved.referer),
                      fetched > 0 {
                resolvedDuration = fetched
            } else {
                resolvedDuration = nil
            }
            guard let itemDuration = resolvedDuration else { return nil }
            total += itemDuration
        }
        let rounded = Int(total.rounded())
        return rounded > 0 ? rounded : nil
    }

    private func resolvePlaylistTarget(for item: Asmr18FansParsedMedia) async -> (url: URL, referer: URL?)? {
        switch item.source {
        case .direct(let url):
            return (url, nil)
        case .signedPlayAPI(let apiURL, let contentID, let filePath, let referer):
            guard let resolved = try? await client.resolveSignedMediaURL(
                apiURL: apiURL,
                contentID: contentID,
                filePath: filePath,
                referer: referer
            ) else {
                return nil
            }
            return (resolved.url, referer)
        }
    }

    private func fetchHLSDuration(for url: URL, rawTrackKey: String, referer: URL? = nil) async -> Double? {
        if let cached = await durationCache.duration(for: rawTrackKey) {
            return cached
        }
        guard var request = try? ExternalSourceRequestFactory.makeGET(url) else {
            return nil
        }
        if let referer {
            request.setValue(referer.absoluteString, forHTTPHeaderField: "Referer")
        }
        guard let (data, response) = try? await AppNetworkSessions.shared.current(session).data(for: request),
              let status = ExternalHTTPValidator.statusCode(response),
              (200..<300).contains(status),
              data.count <= ExternalHTTPValidator.maximumBodyBytes,
              let duration = Self.parseHLSDuration(from: data) else {
            return nil
        }
        await durationCache.store(duration, for: rawTrackKey)
        return duration
    }

    static func parseHLSDuration(from data: Data) -> Double? {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        var total = 0.0
        var hasSegment = false
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.hasPrefix("#EXTINF:"),
                  let rawValue = line.dropFirst(8).split(separator: ",", omittingEmptySubsequences: false).first,
                  let seconds = Double(rawValue),
                  seconds.isFinite, seconds > 0 else { continue }
            total += seconds
            hasSegment = true
        }
        return (hasSegment && total.isFinite && total > 0) ? total : nil
    }
}

private actor Asmr18FansDurationCache {
    private var durations: [String: Double] = [:]

    func duration(for key: String) -> Double? { durations[key] }

    func store(_ duration: Double, for key: String) {
        if durations.count > 128 { durations.removeAll() }
        durations[key] = duration
    }

    func invalidateAll() { durations.removeAll() }
}
