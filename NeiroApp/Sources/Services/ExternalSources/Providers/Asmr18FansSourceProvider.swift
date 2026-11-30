import Foundation

/// WordPress 元数据与主题播放器共同组成一个独立来源；不把 WP 实体 ID 写入主站模型。
struct Asmr18FansSourceProvider: ExternalSourceProvider {
    let descriptor: ExternalSourceDescriptor
    private let client: Asmr18FansClient

    init(session: URLSession = ExternalSourceRequestFactory.makeSession()) {
        var capabilities = SourceCapabilities.readOnlyExternal
        capabilities.supportsProgressiveDownload = false
        capabilities.canNavigateEntities = true
        descriptor = ExternalSourceDescriptor(
            providerID: ExternalSourceID.asmr18FansProvider,
            instanceID: ExternalSourceID.asmr18FansInstance,
            displayName: "ASMR18Fans", badgeName: "ASMR18Fans",
            baseURL: Asmr18FansClient.baseURL, capabilities: capabilities)
        client = Asmr18FansClient(session: session)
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
        let detail = try await client.detail(postID: validate(ref))
        return try makeWork(detail.work, playback: detail.playback)
    }

    func fetchTracks(ref: SourceWorkRef) async throws -> [TrackNode] {
        let detail = try await client.detail(postID: validate(ref))
        return try detail.playback.media.map { media in
            try TrackNode(type: .audio, title: media.title, hash: media.rawTrackKey, duration: media.duration,
                          sourceTrackMount: SourceTrackMount(rawTrackKey: media.rawTrackKey))
        }
    }

    func resolveMedia(track: SourceTrackRef) async throws -> ResolvedExternalMedia {
        let postID = try validate(track.work)
        guard track.rawTrackKey.hasPrefix("post:\(postID)/media:") else { throw ExternalSourceError.mediaNotFound }
        let detail = try await client.detail(postID: postID)
        guard let media = detail.playback.media.first(where: { $0.rawTrackKey == track.rawTrackKey }) else {
            throw ExternalSourceError.mediaNotFound
        }
        return ResolvedExternalMedia(url: media.url, headers: [:],
                                     userAgent: ExternalSourceRequestFactory.userAgent, kind: .hls,
                                     supportsByteRangeCache: false, supportsAudioEffects: false, expiresAt: nil)
    }

    func invalidateDirectoryCache() async { await client.invalidateCache() }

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
}
