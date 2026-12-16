import Foundation

// MARK: - 媒体路由

/// 外源媒体的传输描述；请求头与缓存能力都属于来源，不属于播放器。
struct ExternalMediaRoute: Hashable, Sendable {
    let headers: [String: String]
    let userAgent: String
    let supportsByteRangeCache: Bool
    let supportsAudioEffects: Bool
    /// 地址带签名或经代理重定向，必须每次播放前重新解析。
    let requiresPerPlaybackResolution: Bool
    var kind: ExternalMediaKind = .progressiveAudio
    var expiresAt: Date? = nil
}

/// 音轨的媒体来源路由；asmr.one 走既有镜像与字节缓存，本地导入走本地文件直读，外源走原生资产。
enum AudioMediaRoute: Hashable, Sendable {
    case asmrOne
    case local
    case external(ExternalMediaRoute)
    case selfHosted(headers: [String: String])

    /// 原生播放项所需的请求头；asmr.one 与来源各自提供，不互相借用。
    var headers: [String: String] {
        switch self {
        case .asmrOne:
            return ["Referer": "https://www.asmr.one/"]
        case .local:
            return [:]
        case .external(let route):
            return route.headers
        case .selfHosted(let headers):
            return headers
        }
    }

    var userAgent: String {
        switch self {
        case .asmrOne, .local:
            return APIClient.browserUserAgent
        case .external(let route):
            return route.userAgent
        case .selfHosted:
            return "Neiro"
        }
    }

    var supportsByteRangeCache: Bool {
        switch self {
        case .asmrOne: return true
        case .local, .selfHosted: return false
        case .external(let route): return route.supportsByteRangeCache
        }
    }

    var supportsAudioEffects: Bool {
        switch self {
        case .asmrOne, .local, .selfHosted: return true
        case .external(let route):
            return route.supportsAudioEffects && route.kind == .progressiveAudio
        }
    }

    var isExternal: Bool {
        if case .external = self { return true }
        return false
    }

    var isLocal: Bool {
        if case .local = self { return true }
        return false
    }

    var isSelfHosted: Bool {
        if case .selfHosted = self { return true }
        return false
    }

    /// 仅主站与已隔离的自建库参与收听记录与偏好统计；本地导入与外源不计入。
    var persistsListeningHistory: Bool {
        switch self {
        case .asmrOne, .selfHosted: return true
        case .local, .external: return false
        }
    }

    /// 主站、自建与本地导入作品均支持断点续听与「继续收听」。
    var persistsResumeCheckpoint: Bool {
        switch self {
        case .asmrOne, .local, .selfHosted: return true
        case .external: return false
        }
    }
}

// MARK: - 音轨

/// 从文件树或外部音源提取的可播放音轨，携带媒体地址与作品元数据。
struct AudioTrack: Identifiable, Equatable, Hashable, Sendable {
    /// 播放队列中的身份；节点构造器使用作品 ID 与 hash，直接构造时由调用方提供。
    let id: String
    let title: String
    /// 未解析外源地址为 nil，稳定来源引用在解析后继续保留。
    let streamUrl: String?
    let artist: String?
    let album: String?
    let artworkUrl: String?
    /// 秒。
    let duration: Double?
    let lyricUrl: String?
    let workId: Int?
    /// 服务端真实番号，缺失时不应由作品 ID 猜造。
    let sourceId: String?
    let hash: String?
    /// 本地音频文件路径（离线下载或本地导入时有值）。
    let sourcePath: String?
    let subtitleWorkDirPath: String?
    /// 原始目录参与字幕身份，同 hash 在不同版本目录中仍能分别挂载。
    let subtitleContext: SubtitleTrackContext?
    /// 外部音源的作品身份；asmr.one 音轨为 nil。
    let sourceMount: SourceMountIdentity?
    /// 媒体路由；无默认值，避免新调用点静默落到 asmr.one 链路。
    let mediaRoute: AudioMediaRoute
    let sourceTrackRef: SourceTrackRef?
    /// 作品声优名单；随音轨与待命队列持久化，全屏播放器展开首帧即可展示完整副标题。
    let voiceActors: [String]?

    var pendingSourceTrackRef: SourceTrackRef? { streamUrl == nil ? sourceTrackRef : nil }

    /// 校验集中在模型边界，重取地址前和解析结果安装时使用同一份来源身份。
    var validatedSourceTrackRef: SourceTrackRef? {
        guard mediaRoute.isExternal, let mount = sourceMount, let trackKey = hash,
              let reference = sourceTrackRef,
              Self.matches(reference, mount: mount, trackKey: trackKey) else { return nil }
        return reference
    }

    func needsExternalMediaResolution(at now: Date, startingPlayback: Bool) -> Bool {
        guard case .external(let route) = mediaRoute else { return false }
        return streamUrl == nil || (startingPlayback && route.requiresPerPlaybackResolution)
            || route.expiresAt.map { $0 <= now } == true
    }

    init(id: String,
         title: String,
         streamUrl: String?,
         artist: String? = nil,
         album: String? = nil,
         artworkUrl: String? = nil,
         duration: Double? = nil,
         lyricUrl: String? = nil,
         workId: Int? = nil,
         sourceId: String? = nil,
         hash: String? = nil,
         sourcePath: String? = nil,
         subtitleWorkDirPath: String? = nil,
         sourceMount: SourceMountIdentity? = nil,
         mediaRoute: AudioMediaRoute,
         sourceTrackRef: SourceTrackRef? = nil,
         subtitleContext: SubtitleTrackContext? = nil,
         voiceActors: [String]? = nil) {
        self.id = id
        self.title = title
        self.streamUrl = streamUrl
        self.artist = artist
        self.album = album
        self.artworkUrl = artworkUrl
        self.duration = duration
        self.lyricUrl = lyricUrl
        self.workId = workId
        self.sourceId = sourceId
        self.hash = hash
        self.sourcePath = sourcePath
        self.subtitleWorkDirPath = subtitleWorkDirPath
        self.sourceMount = sourceMount
        self.mediaRoute = mediaRoute
        self.sourceTrackRef = sourceTrackRef
        self.subtitleContext = subtitleContext
        self.voiceActors = voiceActors
    }
}

extension AudioTrack {
    /// 提取并去重非空声优名，空数组归约为 nil 以便按缺失处理。
    static func normalizedVoiceActors(from vas: [Va]?) -> [String]? {
        let names = normalizedVoiceActorNames(vas?.map(\.name))
        return names.isEmpty ? nil : names
    }

    static func normalizedVoiceActorNames(_ raw: [String]?) -> [String] {
        guard let raw else { return [] }
        var seen = Set<String>()
        var result: [String] = []
        for name in raw {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, seen.insert(trimmed).inserted {
                result.append(trimmed)
            }
        }
        return result
    }

    /// 从带有效资源 hash 的音频节点构造播放轨道，其他节点返回 `nil`。
    /// 镜像用于构造流地址；作品标题和社团映射为系统媒体信息中的专辑与艺术家。
    init?(from node: TrackNode, workId: Int?, baseURL: URL, artworkUrl: String?,
          lyricUrl: String? = nil, sourceId: String? = nil,
          workTitle: String? = nil, circleName: String? = nil,
          subtitleContext: SubtitleTrackContext? = nil,
          voiceActors: [String]? = nil,
          mediaRoute: AudioMediaRoute = .asmrOne) {
        guard node.isAudio else { return nil }
        let resolvedStreamURL: URL?
        if mediaRoute.isSelfHosted,
           let raw = node.mediaStreamUrl,
           let directURL = SelfHostedServerStore.resolveURLString(raw, against: baseURL) {
            resolvedStreamURL = directURL
        } else if let hash = node.hash {
            let parts = hash.split(separator: "/")
            if parts.count == 2 {
                resolvedStreamURL = baseURL
                    .appendingPathComponent("api/media/stream")
                    .appendingPathComponent(String(parts[0]))
                    .appendingPathComponent(String(parts[1]))
            } else {
                resolvedStreamURL = nil
            }
        } else {
            resolvedStreamURL = nil
        }
        guard let streamURL = resolvedStreamURL else { return nil }
        let hash = node.hash

        self.id = "\(workId ?? 0)-\(hash ?? streamURL.absoluteString)"
        self.title = node.title
        self.streamUrl = streamURL.absoluteString
        self.album = workTitle
        self.artist = circleName
        self.artworkUrl = artworkUrl
        self.duration = node.duration
        self.lyricUrl = lyricUrl
        self.workId = workId
        self.sourceId = sourceId
        self.hash = hash
        self.sourcePath = nil
        self.subtitleWorkDirPath = nil
        self.sourceMount = nil
        self.mediaRoute = mediaRoute
        self.sourceTrackRef = nil
        self.subtitleContext = subtitleContext
        self.voiceActors = voiceActors
    }

    /// 外部音源的轨道构造入口：直接使用站点媒体地址，不走镜像与哈希拼接。
    /// 媒体能力由来源的 `SourceCapabilities` 决定，这里不假设任何默认值。
    static func external(from node: TrackNode,
                         work: Work,
                         mount: SourceMountIdentity,
                         capabilities: SourceCapabilities,
                         workTitle: String?,
                         circleName: String? = nil,
                         sourceTrackRef: SourceTrackRef? = nil,
                         voiceActors: [String]? = nil) -> AudioTrack? {
        guard node.isAudio,
              let trackKey = node.sourceTrackMount?.rawTrackKey, !trackKey.isEmpty else { return nil }
        if let sourceTrackRef, !matches(sourceTrackRef, mount: mount, trackKey: trackKey) { return nil }
        if capabilities.requiresPerPlaybackMediaResolution && sourceTrackRef == nil { return nil }
        let url: URL?
        if let rawURL = node.mediaStreamUrl {
            guard let parsed = URL(string: rawURL), isValidExternalURL(parsed) else { return nil }
            url = parsed
        } else {
            guard sourceTrackRef != nil else { return nil }
            url = nil
        }

        let resolvedCircle = circleName?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nonEmptyOrNil
            ?? work.resolvedExternalCircleName
        let resolvedVoiceActors = AudioTrack.normalizedVoiceActorNames(voiceActors).nonEmptyOrNil
            ?? work.resolvedExternalVoiceActors.nonEmptyOrNil
        return AudioTrack(
            id: "\(mount.identityKey)|track|\(ExternalSourceIdentity.keyComponent(trackKey))",
            title: node.title,
            streamUrl: url?.absoluteString,
            artist: resolvedCircle,
            album: workTitle,
            artworkUrl: mount.coverURL?.absoluteString,
            duration: node.duration,
            lyricUrl: nil,
            workId: work.id,
            sourceId: mount.catalogRJ,
            hash: trackKey,
            sourcePath: nil,
            subtitleWorkDirPath: nil,
            sourceMount: mount,
            mediaRoute: .external(ExternalMediaRoute(
                headers: [:],
                userAgent: ExternalSourceRequestFactory.userAgent,
                supportsByteRangeCache: capabilities.supportsByteRangeCache,
                supportsAudioEffects: capabilities.supportsAudioEffects,
                requiresPerPlaybackResolution: capabilities.requiresPerPlaybackMediaResolution
            )),
            sourceTrackRef: sourceTrackRef,
            subtitleContext: nil,
            voiceActors: resolvedVoiceActors
        )
    }

    /// 地址和传输信息属于本次解析；稳定引用保留给签名刷新、重试和媒体重置。
    func resolvingExternalMedia(_ media: ResolvedExternalMedia) throws -> AudioTrack {
        guard case .external(let route) = mediaRoute,
              let mount = sourceMount, let reference = validatedSourceTrackRef else {
            throw ExternalSourceError.invalidResponse
        }
        guard Self.isValidExternalURL(media.url) else { throw ExternalSourceError.unsupportedMedia }
        switch media.kind {
        case .progressiveAudio, .hls: break
        case .progressiveVideo, .file: throw ExternalSourceError.unsupportedMedia
        }
        let capabilities = reference.work.descriptor.capabilities
        return AudioTrack(
            id: id, title: title, streamUrl: media.url.absoluteString,
            artist: artist, album: album, artworkUrl: artworkUrl, duration: duration,
            lyricUrl: lyricUrl, workId: workId, sourceId: sourceId, hash: hash,
            sourcePath: sourcePath, subtitleWorkDirPath: subtitleWorkDirPath, sourceMount: mount,
            mediaRoute: .external(ExternalMediaRoute(
                headers: media.headers, userAgent: media.userAgent,
                supportsByteRangeCache: capabilities.supportsByteRangeCache && media.supportsByteRangeCache,
                supportsAudioEffects: capabilities.supportsAudioEffects && media.supportsAudioEffects,
                requiresPerPlaybackResolution: route.requiresPerPlaybackResolution,
                kind: media.kind, expiresAt: media.expiresAt)),
            sourceTrackRef: reference, subtitleContext: subtitleContext, voiceActors: voiceActors)
    }

    private static func matches(_ reference: SourceTrackRef, mount: SourceMountIdentity,
                                 trackKey: String) -> Bool {
        reference.work.identityKey == mount.identityKey
            && ExternalSourceIdentity.keyComponent(reference.rawTrackKey) == ExternalSourceIdentity.keyComponent(trackKey)
    }

    private static func isValidExternalURL(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && url.host?.isEmpty == false
    }

    /// 本地导入音频直读轨道构造入口；优先直读沙盒本地路径，仅写入断点续听，不计入收听统计。
    static func localImported(
        from node: TrackNode,
        sourcePath: String,
        workId: Int,
        sourceId: String?,
        artworkUrl: String?,
        lyricUrl: String?,
        workTitle: String?,
        circleName: String?,
        subtitleContext: SubtitleTrackContext?,
        voiceActors: [String]?
    ) -> AudioTrack? {
        guard node.isAudio, let hash = node.hash, !hash.isEmpty else { return nil }
        return AudioTrack(
            id: "\(workId)-\(hash)",
            title: node.title,
            streamUrl: URL(fileURLWithPath: sourcePath).absoluteString,
            artist: circleName,
            album: workTitle,
            artworkUrl: artworkUrl,
            duration: node.duration,
            lyricUrl: lyricUrl,
            workId: workId,
            sourceId: sourceId,
            hash: hash,
            sourcePath: sourcePath,
            subtitleWorkDirPath: nil,
            sourceMount: nil,
            mediaRoute: .local,
            sourceTrackRef: nil,
            subtitleContext: subtitleContext,
            voiceActors: voiceActors
        )
    }

    /// 替换字幕地址的副本；来源身份与媒体路由必须一并透传，否则会退回 asmr.one 链路。
    func withLyricUrl(_ url: String?) -> AudioTrack {
        AudioTrack(id: id, title: title, streamUrl: streamUrl,
                   artist: artist, album: album, artworkUrl: artworkUrl,
                   duration: duration, lyricUrl: url, workId: workId,
                   sourceId: sourceId, hash: hash, sourcePath: sourcePath,
                   subtitleWorkDirPath: subtitleWorkDirPath,
                   sourceMount: sourceMount, mediaRoute: mediaRoute,
                   sourceTrackRef: sourceTrackRef, subtitleContext: subtitleContext,
                   voiceActors: voiceActors)
    }
}

private extension String {
    var nonEmptyOrNil: String? { isEmpty ? nil : self }
}

private extension Array {
    var nonEmptyOrNil: [Element]? { isEmpty ? nil : self }
}
