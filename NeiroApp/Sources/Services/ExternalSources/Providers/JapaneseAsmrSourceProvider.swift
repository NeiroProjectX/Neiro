import Foundation

/// WordPress 的公开 HTML 来源；媒体始终由本作品页面发现，不按 RJ 猜测备用地址。
actor JapaneseAsmrSourceProvider: ExternalSourceProvider {
    nonisolated let descriptor: ExternalSourceDescriptor
    private let session: URLSession
    private let makeHTMLRequest: @Sendable (URL) async throws -> URLRequest
    private let listingPager = FixedPageSourcePager<Work>()
    private var lastDetail: JapaneseAsmrParsedWork?
    private var detailTasks: [Int: Task<JapaneseAsmrParsedWork, Error>] = [:]
    private var generation: UInt64 = 0

    init(session: URLSession? = nil, verificationSession: JapaneseAsmrVerificationSession? = nil) {
        var capabilities = SourceCapabilities.readOnlyExternal
        capabilities.supportsProgressiveDownload = false
        capabilities.requiresCustomMediaHeaders = true
        self.descriptor = ExternalSourceDescriptor(
            providerID: ExternalSourceID.japaneseAsmrProvider,
            instanceID: ExternalSourceID.japaneseAsmrInstance,
            displayName: "JapaneseASMR", badgeName: "JapaneseASMR",
            baseURL: URL(string: "https://japaneseasmr.com/")!, capabilities: capabilities)
        self.session = session ?? ExternalSourceRequestFactory.makeSession()
        let usesSharedVerification = session == nil
        self.makeHTMLRequest = { url in
            if let verificationSession { return try await verificationSession.request(for: url) }
            if usesSharedVerification { return try await JapaneseAsmrVerificationSession.shared.request(for: url) }
            return try JapaneseAsmrVerificationSession.anonymousRequest(for: url)
        }
    }

    func browse(page: Int, pageSize: Int) async throws -> ExternalSourcePage<Work> {
        try await requestPage(keyword: nil, page: page, requestedSize: pageSize)
    }

    func search(keyword: String, page: Int, pageSize: Int) async throws -> ExternalSourcePage<Work> {
        let query = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        return try await requestPage(keyword: query.isEmpty ? nil : query, page: page, requestedSize: pageSize)
    }

    func fetchWork(ref: SourceWorkRef) async throws -> Work {
        let value = try await detail(for: ref)
        return try makeWork(from: value)
    }

    func fetchTracks(ref: SourceWorkRef) async throws -> [TrackNode] {
        let detail = try await detail(for: ref)
        guard detail.mediaURL != nil else { throw ExternalSourceError.mediaNotFound }
        let key = Self.trackKey(postID: detail.postID)
        return [try TrackNode(type: .audio, title: "本編", hash: key,
                              sourceTrackMount: SourceTrackMount(rawTrackKey: key))]
    }

    func resolveMedia(track: SourceTrackRef) async throws -> ResolvedExternalMedia {
        let postID = try validate(track.work)
        guard track.rawTrackKey == Self.trackKey(postID: postID) else { throw ExternalSourceError.mediaNotFound }
        let detail = try await detail(for: track.work)
        guard let url = detail.mediaURL else { throw ExternalSourceError.mediaNotFound }
        return ResolvedExternalMedia(
            url: url, headers: ["Referer": descriptor.baseURL.absoluteString],
            userAgent: ExternalSourceRequestFactory.userAgent, kind: .hls,
            supportsByteRangeCache: false, supportsAudioEffects: false, expiresAt: nil)
    }

    func invalidateDirectoryCache() async {
        generation &+= 1
        detailTasks.values.forEach { $0.cancel() }
        detailTasks.removeAll()
        lastDetail = nil
        await listingPager.invalidate()
    }

    private func requestPage(keyword: String?, page: Int, requestedSize: Int) async throws -> ExternalSourcePage<Work> {
        try await listingPager.page(key: keyword ?? "", page: page, pageSize: requestedSize,
                                    sourcePageSize: JapaneseAsmrPageParser.pageSize) { sourcePage in
            try await self.sourcePage(keyword: keyword, page: sourcePage)
        }
    }

    private func sourcePage(keyword: String?, page: Int) async throws -> ExternalSourcePage<Work> {
        var components = URLComponents(url: descriptor.baseURL, resolvingAgainstBaseURL: false)!
        components.path = page == 1 ? "/" : "/page/\(page)/"
        if let keyword { components.queryItems = [URLQueryItem(name: "s", value: keyword)] }
        guard let url = components.url else { throw ExternalSourceError.invalidResponse }
        let request = try await makeHTMLRequest(url)
        let html = try await Self.requestHTML(request, session: session)
        let result = try JapaneseAsmrPageParser.parseListing(html: html, requestedPage: page)
        return ExternalSourcePage(items: try result.works.map { try makeWork(from: $0) }, page: page,
                                  pageSize: JapaneseAsmrPageParser.pageSize, totalPages: result.totalPages)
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
        let task = Task {
            let request = try await makeHTMLRequest(url)
            let html = try await Self.requestHTML(request, session: session)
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

    private static func trackKey(postID: Int) -> String { "post:\(postID)/audio:main" }

    private static func requestHTML(_ request: URLRequest, session: URLSession) async throws -> String {
        guard let url = request.url else { throw ExternalSourceError.invalidResponse }
        let (bytes, response) = try await AppNetworkSessions.shared.current(session).bytes(for: request, delegate: JapaneseAsmrHTMLRedirectDelegate())
        guard let finalURL = response.url, JapaneseAsmrVerificationSession.isSamePage(url, finalURL) else {
            throw ExternalSourceError.invalidResponse
        }
        if CloudflareBrowserChallenge.isRequired(response: response) {
            throw ExternalSourceError.browserVerificationRequired(sourcePageURL: url)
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
        let html = try ExternalHTTPValidator.decodeText(data)
        if CloudflareBrowserChallenge.isRequired(response: response, html: html) {
            throw ExternalSourceError.browserVerificationRequired(sourcePageURL: url)
        }
        return html
    }
}
