import Foundation
import Observation

/// 统一管理「全部外源个人记录（独立于主站）」与「按自建服务器隔离的文件树单首记录」。
@MainActor
@Observable
final class ExternalPersonalLibraryStore {
    static let shared = ExternalPersonalLibraryStore()
    nonisolated static let externalDirectoryName = "NeiroExternalLibrary"
    nonisolated static let externalSnapshotFileName = "external_library_v1.json"
    nonisolated static let selfHostedFileTreeFileName = "filetree_library_v1.json"

    private(set) var externalWebWorks: [String: LocalExternalWebWorkRecord] = [:]
    private(set) var externalFileTreeTracks: [String: LocalFileTreeTrackRecord] = [:]
    private(set) var externalPlaylists: [LocalPersonalPlaylist] = []
    private(set) var externalDailyStats: [String: ExternalListeningDayStat] = [:]
    private(set) var externalDailySessions: [String: [ExternalListeningSessionRecord]] = [:]
    private(set) var isRestoringSnapshot = false

    /// 按自建服务器 `scopeKey` (`selfhosted_<UUID>`) 隔离的文件树单首与歌单记录。
    private(set) var selfHostedTracksByScope: [String: [String: LocalFileTreeTrackRecord]] = [:]
    private(set) var selfHostedPlaylistsByScope: [String: [LocalPersonalPlaylist]] = [:]
    private(set) var loadedSelfHostedScopes: Set<String> = []

    @ObservationIgnored private let externalDirectoryURL: URL?
    @ObservationIgnored private let selfHostedBaseURL: URL?
    @ObservationIgnored private var writeTask: Task<Void, Never>?
    @ObservationIgnored private var externalPersistBlockedByCorruptLoad = false
    @ObservationIgnored private var blockedCorruptSelfHostedScopes: Set<String> = []

    init(
        externalDirectoryURL: URL? = ExternalPersonalLibraryStore.defaultExternalDirectory(),
        selfHostedBaseURL: URL? = AccountStorageScope.defaultApplicationSupportDirectory()
    ) {
        self.externalDirectoryURL = externalDirectoryURL
        self.selfHostedBaseURL = selfHostedBaseURL
        loadExternalFromDisk()
    }

    nonisolated static func defaultExternalDirectory() -> URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return base.appendingPathComponent(externalDirectoryName, isDirectory: true)
    }

    // MARK: - 外源网页作品操作（收藏 / 进度 / 续播 / 失效）

    func webWorkRecord(for identityKey: String) -> LocalExternalWebWorkRecord? {
        externalWebWorks[identityKey]
    }

    func webWorkRecord(for work: Work) -> LocalExternalWebWorkRecord? {
        guard let mount = work.sourceMount else { return nil }
        return externalWebWorks[mount.identityKey]
    }

    func isWebWorkFavourite(_ work: Work) -> Bool {
        webWorkRecord(for: work)?.isFavourite == true
    }

    func webWorkProgress(_ work: Work) -> ReviewProgress? {
        webWorkRecord(for: work)?.progress
    }

    func toggleWebWorkFavourite(_ work: Work) {
        guard let mount = work.sourceMount,
              !ExternalSourceID.isDirectoryProvider(providerID: mount.providerID) else { return }
        var record = upsertBaseWebWorkRecord(from: work, mount: mount)
        record.isFavourite.toggle()
        record.updatedAt = Date()
        if record.isFavourite && record.markedAt == nil {
            record.markedAt = Date()
        }
        commitWebWorkRecord(record)
    }

    func ensureWebWorkPersisted(_ work: Work) {
        guard let mount = work.sourceMount,
              !ExternalSourceID.isDirectoryProvider(providerID: mount.providerID) else { return }
        if externalWebWorks[mount.identityKey] != nil { return }
        let record = upsertBaseWebWorkRecord(from: work, mount: mount)
        externalWebWorks[record.identityKey] = record
        persistExternal()
    }

    func setWebWorkProgress(_ progress: ReviewProgress?, for work: Work) {
        guard let mount = work.sourceMount,
              !ExternalSourceID.isDirectoryProvider(providerID: mount.providerID) else { return }
        var record = upsertBaseWebWorkRecord(from: work, mount: mount)
        record.progress = progress
        record.markedAt = progress == nil ? nil : Date()
        record.updatedAt = Date()
        commitWebWorkRecord(record)
    }

    func recordExternalWebPlayback(
        work: Work,
        trackKey: String?,
        trackTitle: String?,
        position: Double,
        duration: Double,
        completed: Bool
    ) {
        guard let mount = work.sourceMount,
              !ExternalSourceID.isDirectoryProvider(providerID: mount.providerID) else { return }
        let effectiveTrackKey = (trackKey?.isEmpty == false ? trackKey : nil) ?? mount.rawWorkKey
        let eligibility = ResumeEligibilityPolicy().evaluate(
            position: position,
            duration: duration,
            trackHash: effectiveTrackKey,
            isCompleted: completed
        )
        let now = Date()
        var record = upsertBaseWebWorkRecord(from: work, mount: mount)

        switch eligibility {
        case .eligible:
            record.lastPlayedAt = now
            if let trackKey, !trackKey.isEmpty { record.lastTrackKey = trackKey }
            if let trackTitle, !trackTitle.isEmpty { record.lastTrackTitle = trackTitle }
            record.lastPosition = max(0, position)
            if duration > 0 { record.lastDuration = duration }
        case .ineligible(let reason):
            switch reason {
            case .completed, .nearEnd:
                record.lastPlayedAt = nil
                record.lastPosition = nil
                record.lastDuration = nil
                record.lastTrackKey = nil
                record.lastTrackTitle = nil
            case .positionTooShort, .missingTrackHash:
                // 不足 5 秒试听不覆盖既有断点，也不提前写入「继续收听」或修改用户手动标记的进度。
                if externalWebWorks[record.identityKey] == nil {
                    return
                }
                if record.isSourceRemoved {
                    record.isSourceRemoved = false
                    record.updatedAt = now
                    commitWebWorkRecord(record)
                }
                return
            }
        }
        record.isSourceRemoved = false
        record.updatedAt = now
        commitWebWorkRecord(record)
    }

    /// 供外源未过 CF 盾但具备 RJ 号时，补齐 DLsite 官方封面与资料（不覆盖既有标题，不改写源站归属）。
    func applyDLsiteEnrichment(
        identityKey: String,
        coverURLString: String?,
        title: String?,
        circleName: String?,
        voiceActors: [String]?,
        genres: [String]?,
        rating: Double?,
        durationSeconds: Int?,
        ageLabel: String?,
        releaseDate: String?
    ) {
        guard var record = externalWebWorks[identityKey] else { return }
        var changed = false
        if (record.coverURLString ?? "").isEmpty, let coverURLString, !coverURLString.isEmpty {
            record.coverURLString = coverURLString
            changed = true
        }
        if record.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || record.title == record.catalogRJ,
           let title, !title.isEmpty {
            record.title = title
            changed = true
        }
        if record.circleName.isEmpty, let circleName, !circleName.isEmpty {
            record.circleName = circleName
            changed = true
        }
        if record.voiceActors.isEmpty, let voiceActors, !voiceActors.isEmpty {
            record.voiceActors = voiceActors
            changed = true
        }
        if record.genres.isEmpty, let genres, !genres.isEmpty {
            record.genres = genres
            changed = true
        }
        if record.rating == nil, let rating {
            record.rating = rating
            changed = true
        }
        if record.durationSeconds == nil, let durationSeconds {
            record.durationSeconds = durationSeconds
            changed = true
        }
        if record.ageLabel == nil, let ageLabel, !ageLabel.isEmpty {
            record.ageLabel = ageLabel
            changed = true
        }
        if record.releaseDate == nil, let releaseDate, !releaseDate.isEmpty {
            record.releaseDate = releaseDate
            changed = true
        }
        guard changed else { return }
        record.updatedAt = Date()
        externalWebWorks[identityKey] = record
        persistExternal()
    }

    func markWebWorkRemoved(identityKey: String) {
        guard var record = externalWebWorks[identityKey], !record.isSourceRemoved else { return }
        record.isSourceRemoved = true
        record.updatedAt = Date()
        externalWebWorks[identityKey] = record
        persistExternal()
    }

    /// 当网页作品后续重新加载成功时，自动撤销误标或短暂下架造成的“原站已移除”状态。
    func clearWebWorkRemoved(identityKey: String, updatedWork: Work? = nil) {
        guard var record = externalWebWorks[identityKey] else { return }
        var changed = false
        if record.isSourceRemoved {
            record.isSourceRemoved = false
            changed = true
        }
        if let updatedWork, let mount = updatedWork.sourceMount {
            if (record.coverURLString ?? "").isEmpty, let cover = mount.coverURL?.absoluteString {
                record.coverURLString = cover
                changed = true
            }
            if record.title.isEmpty && !updatedWork.title.isEmpty {
                record.title = updatedWork.title
                changed = true
            }
        }
        guard changed else { return }
        record.updatedAt = Date()
        externalWebWorks[identityKey] = record
        persistExternal()
    }

    func removeWebWork(identityKey: String) {
        let removed = externalWebWorks.removeValue(forKey: identityKey)
        if removed != nil {
            removePlaylistEntries(matching: .webWork(identityKey: identityKey), in: .external)
            persistExternal()
        }
    }

    /// 仅从「继续收听」撤除网页作品续播断点；保留收藏、进度、歌单及收听统计（无其它保留数据时自动清理）。
    func clearWebWorkContinueListening(identityKey: String) {
        guard var record = externalWebWorks[identityKey] else { return }
        record.lastPlayedAt = nil
        record.lastPosition = nil
        record.lastDuration = nil
        record.lastTrackKey = nil
        record.lastTrackTitle = nil
        record.updatedAt = Date()
        externalWebWorks[identityKey] = record
        pruneUnreferencedExternalRecords()
        persistExternal()
    }

    // MARK: - 文件树单首操作（外源目录站 + 按服务器隔离的自建纯文件树）

    func ensureSelfHostedLoadedIfNeeded(scope: ExternalLibraryScope) {
        guard case .selfHosted = scope else { return }
        let key = scope.scopeKey
        guard !loadedSelfHostedScopes.contains(key) else { return }
        loadedSelfHostedScopes.insert(key)
        guard let dir = AccountStorageScope.scopeDirectory(forAccountKey: key, base: selfHostedBaseURL) else { return }
        let loaded = Self.readSelfHostedSnapshotChecked(inDirectory: dir)
        if loaded.didFailNonEmptyDecode {
            blockedCorruptSelfHostedScopes.insert(key)
        } else {
            blockedCorruptSelfHostedScopes.remove(key)
        }
        let snap = loaded.snapshot
        var trackMap: [String: LocalFileTreeTrackRecord] = [:]
        for item in snap.fileTreeTracks {
            trackMap[item.trackIdentityKey] = item
        }
        selfHostedTracksByScope[key] = trackMap
        selfHostedPlaylistsByScope[key] = snap.playlists
    }

    func trackIdentityKey(
        scope: ExternalLibraryScope,
        providerID: String,
        instanceID: String,
        rawWorkKey: String,
        rawTrackKey: String
    ) -> String {
        let canonicalWork: String
        switch scope {
        case .external:
            canonicalWork = rawWorkKey
        case .selfHosted:
            // 自建目录浏览、作品详情与播放器回调对同一曲目可能处于不同上层入口；
            // 用固定 `"sh"` 归一化工作键段，确保打标、进度与播放断点落在同一条主键。
            canonicalWork = "sh"
        }
        let safeWork = ExternalSourceIdentity.keyComponent(canonicalWork)
        let safeTrack = ExternalSourceIdentity.keyComponent(rawTrackKey)
        return "\(scope.scopeKey)|\(providerID)|\(instanceID)|\(safeWork)|\(safeTrack)"
    }

    func trackRecord(scope: ExternalLibraryScope, identityKey: String) -> LocalFileTreeTrackRecord? {
        switch scope {
        case .external:
            return externalFileTreeTracks[identityKey]
        case .selfHosted:
            ensureSelfHostedLoadedIfNeeded(scope: scope)
            return selfHostedTracksByScope[scope.scopeKey]?[identityKey]
        }
    }

    func ensureFileTreeTrackPersisted(
        scope: ExternalLibraryScope,
        providerID: String,
        instanceID: String,
        twoLetterCode: String,
        directoryPath: String,
        rawWorkKey: String,
        node: TrackNode,
        selfHostedWorkID: Int? = nil,
        artworkURLString: String? = nil
    ) {
        guard let record = buildOrLoadFileTreeRecord(
            scope: scope,
            providerID: providerID,
            instanceID: instanceID,
            twoLetterCode: twoLetterCode,
            directoryPath: directoryPath,
            rawWorkKey: rawWorkKey,
            node: node,
            selfHostedWorkID: selfHostedWorkID,
            artworkURLString: artworkURLString
        ) else { return }
        switch scope {
        case .external:
            if externalFileTreeTracks[record.trackIdentityKey] == nil {
                externalFileTreeTracks[record.trackIdentityKey] = record
                persistExternal()
            }
        case .selfHosted:
            ensureSelfHostedLoadedIfNeeded(scope: scope)
            var map = selfHostedTracksByScope[scope.scopeKey] ?? [:]
            if map[record.trackIdentityKey] == nil {
                map[record.trackIdentityKey] = record
                selfHostedTracksByScope[scope.scopeKey] = map
                persistSelfHosted(scope: scope)
            }
        }
    }

    func toggleFileTreeTrackFavourite(
        scope: ExternalLibraryScope,
        providerID: String,
        instanceID: String,
        twoLetterCode: String,
        directoryPath: String,
        rawWorkKey: String,
        node: TrackNode,
        selfHostedWorkID: Int? = nil,
        artworkURLString: String? = nil
    ) {
        guard var record = buildOrLoadFileTreeRecord(
            scope: scope,
            providerID: providerID,
            instanceID: instanceID,
            twoLetterCode: twoLetterCode,
            directoryPath: directoryPath,
            rawWorkKey: rawWorkKey,
            node: node,
            selfHostedWorkID: selfHostedWorkID,
            artworkURLString: artworkURLString
        ) else { return }
        record.isFavourite.toggle()
        record.isSourceRemoved = false
        record.updatedAt = Date()
        if record.isFavourite && record.markedAt == nil {
            record.markedAt = Date()
        }
        commitFileTreeRecord(record, scope: scope)
    }

    func setFileTreeTrackProgress(
        scope: ExternalLibraryScope,
        providerID: String,
        instanceID: String,
        twoLetterCode: String,
        directoryPath: String,
        rawWorkKey: String,
        node: TrackNode,
        progress: ReviewProgress?,
        selfHostedWorkID: Int? = nil,
        artworkURLString: String? = nil
    ) {
        guard var record = buildOrLoadFileTreeRecord(
            scope: scope,
            providerID: providerID,
            instanceID: instanceID,
            twoLetterCode: twoLetterCode,
            directoryPath: directoryPath,
            rawWorkKey: rawWorkKey,
            node: node,
            selfHostedWorkID: selfHostedWorkID,
            artworkURLString: artworkURLString
        ) else { return }
        record.progress = progress
        record.markedAt = progress == nil ? nil : Date()
        record.isSourceRemoved = false
        record.updatedAt = Date()
        commitFileTreeRecord(record, scope: scope)
    }

    func recordFileTreeTrackPlayback(
        scope: ExternalLibraryScope,
        track: AudioTrack,
        directoryPath: String,
        rawWorkKey explicitRawWorkKey: String? = nil,
        position: Double,
        duration: Double,
        completed: Bool
    ) {
        let providerID = track.sourceMount?.providerID ?? (scope == .external ? ExternalSourceID.alistProvider : "selfhosted")
        let instanceID = track.sourceMount?.instanceID ?? scope.scopeKey
        let rawWorkKey = track.sourceMount?.rawWorkKey ?? explicitRawWorkKey ?? directoryPath
        let rawTrackKey = track.sourceTrackRef?.rawTrackKey ?? track.hash ?? track.streamUrl ?? track.id
        let eligibility = ResumeEligibilityPolicy().evaluate(
            position: position,
            duration: duration,
            trackHash: rawTrackKey,
            isCompleted: completed
        )
        let twoLetter = scope == .external
            ? ExternalSourceID.twoLetterCode(providerID: providerID, instanceID: instanceID)
            : "自建"
        let key = trackIdentityKey(
            scope: scope,
            providerID: providerID,
            instanceID: instanceID,
            rawWorkKey: rawWorkKey,
            rawTrackKey: rawTrackKey
        )
        let now = Date()
        let existing = trackRecord(scope: scope, identityKey: key)

        if case .ineligible(let reason) = eligibility,
           reason == .positionTooShort || reason == .missingTrackHash {
            if var existing, existing.isSourceRemoved {
                existing.isSourceRemoved = false
                existing.updatedAt = now
                commitFileTreeRecord(existing, scope: scope)
            }
            return
        }

        var record = existing ?? LocalFileTreeTrackRecord(
            trackIdentityKey: key,
            scopeKey: scope.scopeKey,
            providerID: providerID,
            instanceID: instanceID,
            twoLetterCode: twoLetter,
            directoryPath: directoryPath,
            rawWorkKey: rawWorkKey,
            rawTrackKey: rawTrackKey,
            trackTitle: track.title,
            fileExt: URL(fileURLWithPath: track.title).pathExtension,
            fileSize: nil,
            durationSeconds: duration > 0 ? duration : track.duration,
            progress: nil,
            isFavourite: false,
            markedAt: nil,
            updatedAt: now,
            lastPlayedAt: nil,
            lastPosition: nil,
            lastDuration: duration > 0 ? duration : track.duration,
            isSourceRemoved: false,
            selfHostedWorkID: track.workId,
            selfHostedTrackHash: track.hash,
            mediaStreamUrl: LocalFileTreeTrackRecord.strippedSignedStreamURL(track.streamUrl),
            artworkURLString: track.artworkUrl?.nilIfEmpty
        )
        if record.mediaStreamUrl == nil,
           let cleanURL = LocalFileTreeTrackRecord.strippedSignedStreamURL(track.streamUrl) {
            record.mediaStreamUrl = cleanURL
        }
        if (record.artworkURLString ?? "").isEmpty, let art = track.artworkUrl?.nilIfEmpty {
            record.artworkURLString = art
        }
        if duration > 0 {
            record.lastDuration = duration
            if record.durationSeconds == nil { record.durationSeconds = duration }
        }
        switch eligibility {
        case .eligible:
            record.lastPlayedAt = now
            record.lastPosition = max(0, position)
            record.hasCompletedPlayback = false
        case .ineligible:
            // 已播完或距结尾不足 10 秒：撤出继续收听并记住完播状态，不自动改写用户手动标记的进度状态。
            record.lastPlayedAt = nil
            record.lastPosition = nil
            record.lastDuration = nil
            record.hasCompletedPlayback = true
        }
        record.isSourceRemoved = false
        record.updatedAt = now
        commitFileTreeRecord(record, scope: scope)
    }

    func markFileTreeTrackRemoved(scope: ExternalLibraryScope, trackIdentityKey: String) {
        guard var record = trackRecord(scope: scope, identityKey: trackIdentityKey), !record.isSourceRemoved else { return }
        record.isSourceRemoved = true
        record.updatedAt = Date()
        switch scope {
        case .external:
            externalFileTreeTracks[trackIdentityKey] = record
            persistExternal()
        case .selfHosted:
            var map = selfHostedTracksByScope[scope.scopeKey] ?? [:]
            map[trackIdentityKey] = record
            selfHostedTracksByScope[scope.scopeKey] = map
            persistSelfHosted(scope: scope)
        }
    }

    /// 当曲目在目录或播放链路中再次确认存在时，立即清除遗留或误判的移除标记。
    func clearFileTreeTrackRemoved(scope: ExternalLibraryScope, trackIdentityKey: String) {
        guard var record = trackRecord(scope: scope, identityKey: trackIdentityKey), record.isSourceRemoved else { return }
        record.isSourceRemoved = false
        record.updatedAt = Date()
        switch scope {
        case .external:
            externalFileTreeTracks[trackIdentityKey] = record
            persistExternal()
        case .selfHosted:
            var map = selfHostedTracksByScope[scope.scopeKey] ?? [:]
            map[trackIdentityKey] = record
            selfHostedTracksByScope[scope.scopeKey] = map
            persistSelfHosted(scope: scope)
        }
    }

    func removeFileTreeTrack(scope: ExternalLibraryScope, trackIdentityKey: String) {
        switch scope {
        case .external:
            if externalFileTreeTracks.removeValue(forKey: trackIdentityKey) != nil {
                removePlaylistEntries(matching: .fileTreeTrack(identityKey: trackIdentityKey), in: .external)
                persistExternal()
            }
        case .selfHosted:
            ensureSelfHostedLoadedIfNeeded(scope: scope)
            var map = selfHostedTracksByScope[scope.scopeKey] ?? [:]
            if map.removeValue(forKey: trackIdentityKey) != nil {
                selfHostedTracksByScope[scope.scopeKey] = map
                removePlaylistEntries(matching: .fileTreeTrack(identityKey: trackIdentityKey), in: scope)
                persistSelfHosted(scope: scope)
            }
        }
    }

    /// 仅从「继续收听」撤除目录单曲续播断点；保留收藏、进度、歌单及收听统计。
    func clearFileTreeTrackContinueListening(scope: ExternalLibraryScope, trackIdentityKey: String) {
        switch scope {
        case .external:
            guard var record = externalFileTreeTracks[trackIdentityKey] else { return }
            record.lastPlayedAt = nil
            record.lastPosition = nil
            record.lastDuration = nil
            record.updatedAt = Date()
            externalFileTreeTracks[trackIdentityKey] = record
            pruneUnreferencedExternalRecords()
            persistExternal()
        case .selfHosted:
            ensureSelfHostedLoadedIfNeeded(scope: scope)
            var map = selfHostedTracksByScope[scope.scopeKey] ?? [:]
            guard var record = map[trackIdentityKey] else { return }
            record.lastPlayedAt = nil
            record.lastPosition = nil
            record.lastDuration = nil
            record.updatedAt = Date()
            map[trackIdentityKey] = record
            selfHostedTracksByScope[scope.scopeKey] = map
            pruneUnreferencedSelfHostedRecords(scope: scope)
            persistSelfHosted(scope: scope)
        }
    }

    /// 从「播放历史」彻底撤除目录单曲的播放记录与已听完标记；保留收藏、手动进度与歌单。
    func clearFileTreeTrackPlaybackHistory(scope: ExternalLibraryScope, trackIdentityKey: String) {
        switch scope {
        case .external:
            guard var record = externalFileTreeTracks[trackIdentityKey] else { return }
            record.lastPlayedAt = nil
            record.lastPosition = nil
            record.lastDuration = nil
            record.hasCompletedPlayback = false
            record.updatedAt = Date()
            externalFileTreeTracks[trackIdentityKey] = record
            pruneUnreferencedExternalRecords()
            persistExternal()
        case .selfHosted:
            ensureSelfHostedLoadedIfNeeded(scope: scope)
            var map = selfHostedTracksByScope[scope.scopeKey] ?? [:]
            guard var record = map[trackIdentityKey] else { return }
            record.lastPlayedAt = nil
            record.lastPosition = nil
            record.lastDuration = nil
            record.hasCompletedPlayback = false
            record.updatedAt = Date()
            map[trackIdentityKey] = record
            selfHostedTracksByScope[scope.scopeKey] = map
            pruneUnreferencedSelfHostedRecords(scope: scope)
            persistSelfHosted(scope: scope)
        }
    }

    // MARK: - 列表查询（按作用域）

    func allWebWorks() -> [LocalExternalWebWorkRecord] {
        Array(externalWebWorks.values)
    }

    func favouriteWebWorks() -> [LocalExternalWebWorkRecord] {
        externalWebWorks.values
            .filter { $0.isFavourite }
            .sorted { ($0.markedAt ?? $0.updatedAt) > ($1.markedAt ?? $1.updatedAt) }
    }

    func progressWebWorks(
        for progress: ReviewProgress,
        sortOrder: ExternalWebWorkSortOrder = .markedAt,
        ascending: Bool = false
    ) -> [LocalExternalWebWorkRecord] {
        let filtered = externalWebWorks.values.filter { $0.progress == progress }
        return filtered.sorted { lhs, rhs in
            let primary: ComparisonResult
            switch sortOrder {
            case .markedAt:
                let lDate = lhs.markedAt ?? lhs.updatedAt
                let rDate = rhs.markedAt ?? rhs.updatedAt
                primary = lDate < rDate ? .orderedAscending : (lDate > rDate ? .orderedDescending : .orderedSame)
            case .releaseDate:
                let lRel = lhs.releaseDate?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let rRel = rhs.releaseDate?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if lRel.isEmpty != rRel.isEmpty {
                    // 缺失发售日期的条目无论升降序始终排在末尾，避免空值顶到首页首屏。
                    return !lRel.isEmpty
                }
                primary = lRel.localizedStandardCompare(rRel)
            case .rating:
                let lRate = lhs.rating ?? -1
                let rRate = rhs.rating ?? -1
                if (lhs.rating == nil) != (rhs.rating == nil) {
                    return lhs.rating != nil
                }
                primary = lRate < rRate ? .orderedAscending : (lRate > rRate ? .orderedDescending : .orderedSame)
            case .title:
                primary = lhs.title.localizedStandardCompare(rhs.title)
            }
            if primary != .orderedSame {
                return ascending ? (primary == .orderedAscending) : (primary == .orderedDescending)
            }
            let lMark = lhs.markedAt ?? lhs.updatedAt
            let rMark = rhs.markedAt ?? rhs.updatedAt
            if lMark != rMark { return lMark > rMark }
            return lhs.identityKey < rhs.identityKey
        }
    }

    func continueListeningWebWorks(limit: Int = 6) -> [LocalExternalWebWorkRecord] {
        let policy = ResumeEligibilityPolicy()
        return Array(externalWebWorks.values
            .filter { rec in
                guard rec.lastPlayedAt != nil else { return false }
                return policy.evaluate(
                    position: rec.lastPosition ?? 0,
                    duration: rec.lastDuration ?? 0,
                    trackHash: rec.lastTrackKey ?? rec.rawWorkKey,
                    isCompleted: false
                ) == .eligible
            }
            .sorted { ($0.lastPlayedAt ?? .distantPast) > ($1.lastPlayedAt ?? .distantPast) }
            .prefix(limit))
    }

    func allFileTreeTracks(scope: ExternalLibraryScope) -> [LocalFileTreeTrackRecord] {
        switch scope {
        case .external:
            return Array(externalFileTreeTracks.values)
        case .selfHosted:
            ensureSelfHostedLoadedIfNeeded(scope: scope)
            return Array((selfHostedTracksByScope[scope.scopeKey] ?? [:]).values)
        }
    }

    var hasAnyProgressWebWorks: Bool {
        externalWebWorks.values.contains { $0.progress != nil }
    }

    func hasAnyProgressFileTreeTracks(scope: ExternalLibraryScope) -> Bool {
        allFileTreeTracks(scope: scope).contains { $0.progress != nil }
    }

    func favouriteFileTreeTracks(scope: ExternalLibraryScope) -> [LocalFileTreeTrackRecord] {
        allFileTreeTracks(scope: scope)
            .filter { $0.isFavourite }
            .sorted { ($0.markedAt ?? $0.updatedAt) > ($1.markedAt ?? $1.updatedAt) }
    }

    func progressFileTreeTracks(
        scope: ExternalLibraryScope,
        for progress: ReviewProgress,
        sortOrder: FileTreeTrackSortOrder = .markedAt,
        ascending: Bool = false
    ) -> [LocalFileTreeTrackRecord] {
        let filtered = allFileTreeTracks(scope: scope).filter { $0.progress == progress }
        return filtered.sorted { lhs, rhs in
            let primary: ComparisonResult
            switch sortOrder {
            case .markedAt:
                let lDate = lhs.markedAt ?? lhs.updatedAt
                let rDate = rhs.markedAt ?? rhs.updatedAt
                primary = lDate < rDate ? .orderedAscending : (lDate > rDate ? .orderedDescending : .orderedSame)
            case .title:
                primary = lhs.trackTitle.localizedStandardCompare(rhs.trackTitle)
            case .duration:
                let lDur = lhs.durationSeconds ?? lhs.lastDuration ?? -1
                let rDur = rhs.durationSeconds ?? rhs.lastDuration ?? -1
                if (lhs.durationSeconds ?? lhs.lastDuration) == nil && (rhs.durationSeconds ?? rhs.lastDuration) != nil {
                    return false
                }
                if (lhs.durationSeconds ?? lhs.lastDuration) != nil && (rhs.durationSeconds ?? rhs.lastDuration) == nil {
                    return true
                }
                primary = lDur < rDur ? .orderedAscending : (lDur > rDur ? .orderedDescending : .orderedSame)
            }
            if primary != .orderedSame {
                return ascending ? (primary == .orderedAscending) : (primary == .orderedDescending)
            }
            let lMark = lhs.markedAt ?? lhs.updatedAt
            let rMark = rhs.markedAt ?? rhs.updatedAt
            if lMark != rMark { return lMark > rMark }
            return lhs.trackIdentityKey < rhs.trackIdentityKey
        }
    }

    func continueListeningFileTreeTracks(scope: ExternalLibraryScope, limit: Int = 6) -> [LocalFileTreeTrackRecord] {
        let policy = ResumeEligibilityPolicy()
        return Array(allFileTreeTracks(scope: scope)
            .filter { rec in
                guard rec.lastPlayedAt != nil else { return false }
                return policy.evaluate(
                    position: rec.lastPosition ?? 0,
                    duration: rec.lastDuration ?? 0,
                    trackHash: rec.rawTrackKey,
                    isCompleted: false
                ) == .eligible
            }
            .sorted { ($0.lastPlayedAt ?? .distantPast) > ($1.lastPlayedAt ?? .distantPast) }
            .prefix(limit))
    }

    // MARK: - 本地播放列表操作

    func playlists(for scope: ExternalLibraryScope) -> [LocalPersonalPlaylist] {
        switch scope {
        case .external:
            return externalPlaylists.sorted { $0.updatedAt > $1.updatedAt }
        case .selfHosted:
            ensureSelfHostedLoadedIfNeeded(scope: scope)
            return (selfHostedPlaylistsByScope[scope.scopeKey] ?? []).sorted { $0.updatedAt > $1.updatedAt }
        }
    }

    @discardableResult
    func createPlaylist(
        title: String,
        description: String? = nil,
        scope: ExternalLibraryScope
    ) -> LocalPersonalPlaylist {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedDesc = description?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let now = Date()
        let playlist = LocalPersonalPlaylist(
            id: UUID(),
            scopeKey: scope.scopeKey,
            title: trimmed.isEmpty ? NeiroLocalization.string("新建列表") : trimmed,
            description: trimmedDesc,
            createdAt: now,
            updatedAt: now,
            entries: []
        )
        switch scope {
        case .external:
            externalPlaylists.insert(playlist, at: 0)
            persistExternal()
        case .selfHosted:
            ensureSelfHostedLoadedIfNeeded(scope: scope)
            var list = selfHostedPlaylistsByScope[scope.scopeKey] ?? []
            list.insert(playlist, at: 0)
            selfHostedPlaylistsByScope[scope.scopeKey] = list
            persistSelfHosted(scope: scope)
        }
        return playlist
    }

    func updatePlaylist(
        id: UUID,
        title: String,
        description: String? = nil,
        scope: ExternalLibraryScope
    ) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let trimmedDesc = description?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        mutatePlaylist(id: id, scope: scope) { pl in
            pl.title = trimmed
            pl.description = trimmedDesc
            pl.updatedAt = Date()
        }
    }

    func renamePlaylist(id: UUID, newTitle: String, scope: ExternalLibraryScope) {
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        mutatePlaylist(id: id, scope: scope) { pl in
            pl.title = trimmed
            pl.updatedAt = Date()
        }
    }

    func deletePlaylist(id: UUID, scope: ExternalLibraryScope) {
        switch scope {
        case .external:
            externalPlaylists.removeAll { $0.id == id }
            pruneUnreferencedExternalRecords()
            persistExternal()
        case .selfHosted:
            ensureSelfHostedLoadedIfNeeded(scope: scope)
            var list = selfHostedPlaylistsByScope[scope.scopeKey] ?? []
            list.removeAll { $0.id == id }
            selfHostedPlaylistsByScope[scope.scopeKey] = list
            pruneUnreferencedSelfHostedRecords(scope: scope)
            persistSelfHosted(scope: scope)
        }
    }

    func addEntry(_ kind: LocalPersonalPlaylistEntry.Kind, toPlaylist playlistID: UUID, scope: ExternalLibraryScope) {
        let entry = LocalPersonalPlaylistEntry(kind: kind, addedAt: Date())
        mutatePlaylist(id: playlistID, scope: scope) { pl in
            guard !pl.entries.contains(where: { $0.stableKey == entry.stableKey }) else { return }
            pl.entries.insert(entry, at: 0)
            pl.updatedAt = Date()
        }
    }

    func removeEntry(stableKey: String, fromPlaylist playlistID: UUID, scope: ExternalLibraryScope) {
        mutatePlaylist(id: playlistID, scope: scope) { pl in
            pl.entries.removeAll { $0.stableKey == stableKey }
            pl.updatedAt = Date()
        }
        switch scope {
        case .external:
            pruneUnreferencedExternalRecords()
            persistExternal()
        case .selfHosted:
            pruneUnreferencedSelfHostedRecords(scope: scope)
            persistSelfHosted(scope: scope)
        }
    }

    func playlistMembershipCount(for stableKey: String, scope: ExternalLibraryScope) -> Int {
        playlists(for: scope).filter { pl in
            pl.entries.contains(where: { $0.stableKey == stableKey })
        }.count
    }

    func containsEntry(_ stableKey: String, inPlaylist playlistID: UUID, scope: ExternalLibraryScope) -> Bool {
        playlists(for: scope).first { $0.id == playlistID }?.entries.contains { $0.stableKey == stableKey } ?? false
    }

    // MARK: - 外源收听统计（对齐主站 2 分钟有效收听门槛，不含癖好雷达）

    func recordExternalListeningDelta(
        seconds: Double,
        track: AudioTrack,
        isNewTrackPlay: Bool,
        at date: Date = Date(),
        calendar: Calendar = .current
    ) {
        guard track.mediaRoute.isExternal,
              seconds.isFinite,
              seconds > 0.5 || isNewTrackPlay else { return }
        let clampedSeconds = min(43_200.0, max(0, seconds))
        let code: String = {
            if let mount = track.sourceMount {
                return ExternalSourceID.twoLetterCode(providerID: mount.providerID, instanceID: mount.instanceID)
            }
            return "EX"
        }()
        let mount = track.sourceMount
        let itemKey: String = {
            if let mount, !ExternalSourceID.isDirectoryProvider(providerID: mount.providerID) {
                return mount.identityKey
            }
            if let ref = track.sourceTrackRef {
                let p = mount?.providerID ?? ExternalSourceID.alistProvider
                let inst = mount?.instanceID ?? ""
                let w = mount?.rawWorkKey ?? ""
                return trackIdentityKey(scope: .external, providerID: p, instanceID: inst, rawWorkKey: w, rawTrackKey: ref.rawTrackKey)
            }
            return mount?.identityKey ?? track.id
        }()

        let trackKey = track.sourceTrackRef?.rawTrackKey ?? track.hash ?? track.streamUrl ?? track.id
        let rawWorkKey = mount?.rawWorkKey ?? ""
        let resolvedWorkTitle: String = {
            if let album = track.album?.trimmingCharacters(in: .whitespacesAndNewlines), !album.isEmpty {
                return album
            }
            if let mountTitle = mount?.presentedTitle, !mountTitle.isEmpty {
                return mountTitle
            }
            return track.title
        }()
        let stableWorkID = mount.map { LocalExternalWebWorkRecord.virtualWorkID(for: $0.identityKey) }
            ?? (track.workId ?? LocalExternalWebWorkRecord.virtualWorkID(for: itemKey))
        let coverStr = track.artworkUrl?.nilIfEmpty ?? mount?.coverURL?.absoluteString

        // 零时长起播建账：直接落在当前时刻所在统计日。
        guard clampedSeconds > 0 else {
            let dayKey = Self.dayKey(for: date, calendar: calendar)
            var daySessions = externalDailySessions[dayKey] ?? []
            let newSession = ExternalListeningSessionRecord(
                id: UUID().uuidString,
                statisticalDay: dayKey,
                itemKey: itemKey,
                twoLetterCode: code,
                providerID: mount?.providerID ?? ExternalSourceID.alistProvider,
                instanceID: mount?.instanceID ?? "",
                rawWorkKey: rawWorkKey,
                workID: stableWorkID,
                workTitle: resolvedWorkTitle,
                circleName: track.artist ?? "",
                catalogRJ: mount?.catalogRJ ?? track.sourceId,
                coverURLString: coverStr,
                trackKey: trackKey,
                trackTitle: track.title,
                startedAt: date,
                endedAt: date,
                durationSeconds: 0,
                countsAsTrackPlay: isNewTrackPlay,
                hourBuckets: [:]
            )
            daySessions.append(newSession)
            externalDailySessions[dayKey] = daySessions
            reconcileExternalDailyStat(forDayKey: dayKey, calendar: calendar)
            persistExternal()
            return
        }

        // 按 [intervalStart, date) 真实跨小时/跨自然日边界切分，避免后台长播放仅记入唤醒时刻的单一小时。
        let intervalStart = date.addingTimeInterval(-clampedSeconds)
        let hourSlices = Self.splitHourSegments(from: intervalStart, to: date, calendar: calendar)
        let groupedByDay = Dictionary(grouping: hourSlices, by: \.dayKey)
        var dirtyDays = Set<String>()

        for dayKey in groupedByDay.keys.sorted() {
            guard let slices = groupedByDay[dayKey], let firstSlice = slices.first, let lastSlice = slices.last else { continue }
            let dayDuration = slices.reduce(0.0) { $0 + $1.seconds }
            guard dayDuration > 0 else { continue }
            var daySessions = externalDailySessions[dayKey] ?? []
            let sliceStart = firstSlice.start
            let sliceEnd = lastSlice.end

            // 同轨非新起播：以区间起点相对上次结束时间判定连续性，即使后台唤醒间隔超过 15 分钟也能接回原会话。
            if !isNewTrackPlay,
               let idx = daySessions.lastIndex(where: {
                   $0.itemKey == itemKey && $0.trackKey == trackKey
                       && abs(sliceStart.timeIntervalSince($0.endedAt)) <= 900
               }) {
                if daySessions[idx].hourBuckets.isEmpty && daySessions[idx].durationSeconds > 0 {
                    let legacyHour = calendar.component(.hour, from: daySessions[idx].endedAt)
                    daySessions[idx].hourBuckets[legacyHour, default: 0] += daySessions[idx].durationSeconds
                }
                daySessions[idx].endedAt = max(daySessions[idx].endedAt, sliceEnd)
                daySessions[idx].durationSeconds += dayDuration
                for piece in slices {
                    daySessions[idx].hourBuckets[piece.hour, default: 0] += piece.seconds
                }
                if (daySessions[idx].coverURLString ?? "").isEmpty, let coverStr {
                    daySessions[idx].coverURLString = coverStr
                }
                externalDailySessions[dayKey] = daySessions
            } else {
                var buckets: [Int: Double] = [:]
                for piece in slices {
                    buckets[piece.hour, default: 0] += piece.seconds
                }
                let countsPlay = isNewTrackPlay && (dayKey == Self.dayKey(for: intervalStart, calendar: calendar))
                let newSession = ExternalListeningSessionRecord(
                    id: UUID().uuidString,
                    statisticalDay: dayKey,
                    itemKey: itemKey,
                    twoLetterCode: code,
                    providerID: mount?.providerID ?? ExternalSourceID.alistProvider,
                    instanceID: mount?.instanceID ?? "",
                    rawWorkKey: rawWorkKey,
                    workID: stableWorkID,
                    workTitle: resolvedWorkTitle,
                    circleName: track.artist ?? "",
                    catalogRJ: mount?.catalogRJ ?? track.sourceId,
                    coverURLString: coverStr,
                    trackKey: trackKey,
                    trackTitle: track.title,
                    startedAt: sliceStart,
                    endedAt: sliceEnd,
                    durationSeconds: dayDuration,
                    countsAsTrackPlay: countsPlay,
                    hourBuckets: buckets
                )
                daySessions.append(newSession)
                externalDailySessions[dayKey] = daySessions
            }
            dirtyDays.insert(dayKey)
        }

        for dayKey in dirtyDays {
            reconcileExternalDailyStat(forDayKey: dayKey, calendar: calendar)
        }
        persistExternal()
    }

    private struct HourIntervalSlice {
        let dayKey: String
        let hour: Int
        let start: Date
        let end: Date
        var seconds: Double { max(0, end.timeIntervalSince(start)) }
    }

    private static func splitHourSegments(
        from start: Date,
        to end: Date,
        calendar: Calendar
    ) -> [HourIntervalSlice] {
        guard end > start else { return [] }
        var slices: [HourIntervalSlice] = []
        var cursor = start
        var iterations = 0
        while cursor < end && iterations < 512 {
            iterations += 1
            let day = dayKey(for: cursor, calendar: calendar)
            let hour = calendar.component(.hour, from: cursor)
            let hourStart = calendar.dateInterval(of: .hour, for: cursor)?.start ?? cursor
            let nextBoundary = calendar.date(byAdding: .hour, value: 1, to: hourStart) ?? end
            let segmentEnd = min(end, nextBoundary > cursor ? nextBoundary : end)
            if segmentEnd > cursor {
                slices.append(HourIntervalSlice(dayKey: day, hour: hour, start: cursor, end: segmentEnd))
            }
            if segmentEnd <= cursor { break }
            cursor = segmentEnd
        }
        return slices
    }

    func externalSessions(forDayKey dayKey: String) -> [ExternalListeningSessionRecord] {
        (externalDailySessions[dayKey] ?? []).sorted { $0.startedAt < $1.startedAt }
    }

    /// 仅返回达到主站统计门槛（>= 120s）的外部会话记录。
    func externalProjectedSessions(forDayKey dayKey: String) -> [ExternalListeningSessionRecord] {
        externalSessions(forDayKey: dayKey)
            .filter { $0.durationSeconds >= ListeningStatistics.minimumProjectionSeconds }
    }

    func deleteExternalSessions(ids: [String], dayKey: String) {
        let target = Set(ids)
        guard !target.isEmpty else { return }
        var daySessions = externalDailySessions[dayKey] ?? []
        let removed = daySessions.filter { target.contains($0.id) }
        guard !removed.isEmpty else { return }
        daySessions.removeAll { target.contains($0.id) }
        if daySessions.isEmpty {
            externalDailySessions.removeValue(forKey: dayKey)
        } else {
            externalDailySessions[dayKey] = daySessions
        }
        reconcileExternalDailyStat(forDayKey: dayKey, calendar: .current)
        persistExternal()
    }

    /// 清空外源全部收听统计与继续收听断点；个人收藏、进度标记及本机歌单完全保留。
    func clearAllExternalListeningData() {
        externalDailyStats.removeAll()
        externalDailySessions.removeAll()
        let now = Date()
        for key in Array(externalWebWorks.keys) {
            guard var record = externalWebWorks[key],
                  record.lastPlayedAt != nil || (record.lastPosition ?? 0) > 0 || record.lastDuration != nil else { continue }
            record.lastPlayedAt = nil
            record.lastPosition = nil
            record.lastDuration = nil
            record.lastTrackKey = nil
            record.lastTrackTitle = nil
            record.updatedAt = now
            externalWebWorks[key] = record
        }
        for key in Array(externalFileTreeTracks.keys) {
            guard var record = externalFileTreeTracks[key],
                  record.lastPlayedAt != nil || (record.lastPosition ?? 0) > 0 || record.lastDuration != nil || record.hasCompletedPlayback else { continue }
            record.lastPlayedAt = nil
            record.lastPosition = nil
            record.lastDuration = nil
            record.hasCompletedPlayback = false
            record.updatedAt = now
            externalFileTreeTracks[key] = record
        }
        pruneUnreferencedExternalRecords()
        persistExternal()
    }

    private func reconcileExternalDailyStat(forDayKey dayKey: String, calendar: Calendar = .current) {
        let sessions = externalDailySessions[dayKey] ?? []
        let qualified = sessions.filter { $0.durationSeconds >= ListeningStatistics.minimumProjectionSeconds }
        guard !qualified.isEmpty else {
            externalDailyStats.removeValue(forKey: dayKey)
            return
        }
        var totalSeconds = 0.0
        var trackPlays = 0
        var secondsBySiteCode: [String: Double] = [:]
        var hourlySeconds: [Int: Double] = [:]
        var touchedItemKeys = Set<String>()
        var touchedTrackKeys = Set<String>()
        for session in qualified {
            totalSeconds += session.durationSeconds
            if session.countsAsTrackPlay {
                trackPlays += 1
            }
            touchedItemKeys.insert(session.itemKey)
            touchedTrackKeys.insert("\(session.itemKey)|\(session.trackKey)")
            secondsBySiteCode[session.twoLetterCode, default: 0] += session.durationSeconds
            let buckets = session.hourBuckets.isEmpty
                ? [calendar.component(.hour, from: session.endedAt): session.durationSeconds]
                : session.hourBuckets
            for (hour, sec) in buckets {
                hourlySeconds[hour, default: 0] += sec
            }
        }
        externalDailyStats[dayKey] = ExternalListeningDayStat(
            dayKey: dayKey,
            totalSeconds: totalSeconds,
            trackPlays: max(trackPlays, touchedTrackKeys.count),
            secondsBySiteCode: secondsBySiteCode,
            hourlySeconds: hourlySeconds,
            touchedItemKeys: touchedItemKeys
        )
    }

    private func reconcileLoadedExternalDailyStats() {
        for dayKey in externalDailySessions.keys {
            reconcileExternalDailyStat(forDayKey: dayKey)
        }
        // 清理低于 2 分钟门槛的旧日汇总记录，与主站保持一致。
        for (dayKey, stat) in externalDailyStats where externalDailySessions[dayKey] == nil {
            if stat.totalSeconds < ListeningStatistics.minimumProjectionSeconds {
                externalDailyStats.removeValue(forKey: dayKey)
            }
        }
    }

    private var projectedExternalDailyStats: [ExternalListeningDayStat] {
        externalDailyStats.values.filter {
            $0.totalSeconds >= ListeningStatistics.minimumProjectionSeconds
        }
    }

    var totalExternalListeningSeconds: Double {
        projectedExternalDailyStats.reduce(0) { $0 + $1.totalSeconds }
    }

    var totalExternalItemsCount: Int {
        var keys = Set<String>()
        for stat in projectedExternalDailyStats {
            keys.formUnion(stat.touchedItemKeys)
        }
        return keys.count
    }

    func externalStatsSlice(
        daysBack: Int?,
        referenceDate: Date = Date(),
        calendar: Calendar = .current
    ) -> (seconds: Double, itemCount: Int, trackPlays: Int, activeDays: Int, bySite: [(code: String, seconds: Double)], hourly: [Int: Double]) {
        let cutoffKey: String? = daysBack.flatMap { back in
            calendar.date(byAdding: .day, value: -(max(0, back - 1)), to: calendar.startOfDay(for: referenceDate))
                .map { Self.dayKey(for: $0, calendar: calendar) }
        }
        var total = 0.0
        var plays = 0
        var activeDays = 0
        var touched = Set<String>()
        var siteTotals: [String: Double] = [:]
        var hourlyTotals: [Int: Double] = [:]

        for stat in projectedExternalDailyStats {
            if let cutoffKey, stat.dayKey < cutoffKey { continue }
            guard stat.totalSeconds > 0 else { continue }
            activeDays += 1
            total += stat.totalSeconds
            plays += stat.trackPlays
            touched.formUnion(stat.touchedItemKeys)
            for (code, sec) in stat.secondsBySiteCode {
                siteTotals[code, default: 0] += sec
            }
            for (hour, sec) in stat.hourlySeconds {
                hourlyTotals[hour, default: 0] += sec
            }
        }
        let sortedSites = siteTotals
            .filter { $0.value > 0 }
            .sorted { $0.value > $1.value }
            .map { (code: $0.key, seconds: $0.value) }
        return (total, touched.count, plays, activeDays, sortedSites, hourlyTotals)
    }

    func featuredExternalSession(
        daysBack: Int?,
        referenceDate: Date = Date(),
        calendar: Calendar = .current
    ) -> ExternalListeningSessionRecord? {
        let cutoff = daysBack.flatMap { back in
            calendar.date(byAdding: .day, value: -(max(0, back - 1)), to: calendar.startOfDay(for: referenceDate))
        }
        return externalDailySessions.values.flatMap { $0 }
            .filter { s in
                guard s.durationSeconds >= ListeningStatistics.minimumProjectionSeconds else { return false }
                if let cutoff { return s.endedAt >= cutoff }
                return true
            }
            .sorted { $0.durationSeconds > $1.durationSeconds }
            .first
    }

    func externalProjectedDaySeconds(calendar: Calendar = .current) -> [Date: Double] {
        var result: [Date: Double] = [:]
        let df = DateFormatter()
        df.calendar = calendar
        df.timeZone = calendar.timeZone
        df.dateFormat = "yyyy-MM-dd"
        for stat in projectedExternalDailyStats {
            if let date = df.date(from: stat.dayKey) {
                result[calendar.startOfDay(for: date)] = stat.totalSeconds
            }
        }
        return result
    }

    func externalProjectedYears(calendar: Calendar = .current) -> [Int] {
        var years: Set<Int> = [calendar.component(.year, from: Date())]
        for stat in projectedExternalDailyStats {
            if let y = Int(stat.dayKey.prefix(4)) {
                years.insert(y)
            }
        }
        return years.sorted(by: >)
    }

    nonisolated static func dayKey(for date: Date, calendar: Calendar = .current) -> String {
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", comps.year ?? 1970, comps.month ?? 1, comps.day ?? 1)
    }

    // MARK: - 备份导入 / 导出

    func exportExternalSnapshot() -> ExternalPersonalLibrarySnapshot {
        ExternalPersonalLibrarySnapshot(
            version: ExternalPersonalLibrarySnapshot.currentVersion,
            webWorks: externalWebWorks.values.sorted { $0.identityKey < $1.identityKey },
            fileTreeTracks: externalFileTreeTracks.values.sorted { $0.trackIdentityKey < $1.trackIdentityKey },
            playlists: externalPlaylists,
            dailyStats: externalDailyStats.values.sorted { $0.dayKey < $1.dayKey },
            dailySessions: externalDailySessions.values.flatMap { $0 }.sorted { $0.startedAt < $1.startedAt }
        )
    }

    func restoreExternalSnapshot(_ snapshot: ExternalPersonalLibrarySnapshot?, overwriteExisting: Bool) {
        isRestoringSnapshot = true
        defer { isRestoringSnapshot = false }
        if overwriteExisting {
            externalPersistBlockedByCorruptLoad = false
        }
        if overwriteExisting {
            externalWebWorks.removeAll()
            externalFileTreeTracks.removeAll()
            externalPlaylists.removeAll()
            externalDailyStats.removeAll()
            externalDailySessions.removeAll()
        }
        guard let snapshot else {
            persistExternal()
            return
        }
        var plByID = Dictionary(externalPlaylists.map { ($0.id, $0) }, uniquingKeysWith: { a, b in a.updatedAt >= b.updatedAt ? a : b })
        for pl in snapshot.playlists {
            if let existing = plByID[pl.id], existing.updatedAt >= pl.updatedAt { continue }
            plByID[pl.id] = pl
        }
        externalPlaylists = Array(plByID.values).sorted { $0.updatedAt > $1.updatedAt }
        var referencedWebKeys = Set<String>()
        var referencedTrackKeys = Set<String>()
        for pl in externalPlaylists {
            for entry in pl.entries {
                switch entry.kind {
                case .webWork(let key): referencedWebKeys.insert(key)
                case .fileTreeTrack(let key): referencedTrackKeys.insert(key)
                case .catalogWork: break
                }
            }
        }
        for w in snapshot.webWorks where w.shouldPersist || referencedWebKeys.contains(w.identityKey) {
            if let existing = externalWebWorks[w.identityKey], existing.updatedAt >= w.updatedAt { continue }
            externalWebWorks[w.identityKey] = w
        }
        for tr in snapshot.fileTreeTracks where tr.shouldPersist || referencedTrackKeys.contains(tr.trackIdentityKey) {
            if let existing = externalFileTreeTracks[tr.trackIdentityKey], existing.updatedAt >= tr.updatedAt { continue }
            externalFileTreeTracks[tr.trackIdentityKey] = tr
        }
        for stat in snapshot.dailyStats {
            if let existing = externalDailyStats[stat.dayKey] {
                if !overwriteExisting {
                    externalDailyStats[stat.dayKey] = existing.merged(with: stat)
                } else {
                    externalDailyStats[stat.dayKey] = stat
                }
            } else {
                externalDailyStats[stat.dayKey] = stat
            }
        }
        for session in snapshot.dailySessions {
            var existingDay = externalDailySessions[session.statisticalDay] ?? []
            if let idx = existingDay.firstIndex(where: { $0.id == session.id }) {
                if overwriteExisting || session.durationSeconds > existingDay[idx].durationSeconds {
                    existingDay[idx] = session
                }
            } else {
                existingDay.append(session)
            }
            externalDailySessions[session.statisticalDay] = existingDay
        }
        reconcileLoadedExternalDailyStats()
        persistExternal()
    }

    nonisolated static func readSelfHostedSnapshot(inDirectory directory: URL) -> SelfHostedFileTreeSnapshot {
        readSelfHostedSnapshotChecked(inDirectory: directory).snapshot
    }

    nonisolated private static func readSelfHostedSnapshotChecked(inDirectory directory: URL) -> (snapshot: SelfHostedFileTreeSnapshot, didFailNonEmptyDecode: Bool) {
        let url = directory.appendingPathComponent(selfHostedFileTreeFileName, isDirectory: false)
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), !data.isEmpty else {
            return (SelfHostedFileTreeSnapshot(), false)
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            let decoded = try SelfHostedFileTreeSnapshot.decodeCheckingRecovery(from: data, using: decoder)
            if decoded.hadLossyRecovery {
                NeiroLogger(category: "ExternalLibrary").error("自建目录库存在部分损坏字段，已备份原始文件")
                preserveCorruptSnapshotCopy(at: url, data: data)
                if decoded.snapshot.isEmpty {
                    return (SelfHostedFileTreeSnapshot(), true)
                }
            }
            return (decoded.snapshot, false)
        } catch {
            NeiroLogger(category: "ExternalLibrary").error("自建目录库解码失败：\(error.localizedDescription)")
            preserveCorruptSnapshotCopy(at: url, data: data)
            return (SelfHostedFileTreeSnapshot(), true)
        }
    }

    nonisolated static func writeSelfHostedSnapshot(
        _ snapshot: SelfHostedFileTreeSnapshot?,
        toDirectory directory: URL,
        overwriteExisting: Bool
    ) {
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(selfHostedFileTreeFileName, isDirectory: false)
        guard let snapshot else {
            if overwriteExisting {
                try? fm.removeItem(at: url)
            }
            return
        }
        let merged: SelfHostedFileTreeSnapshot
        if overwriteExisting {
            merged = snapshot
        } else {
            let existing = readSelfHostedSnapshot(inDirectory: directory)
            var pls = Dictionary(existing.playlists.map { ($0.id, $0) }, uniquingKeysWith: { a, b in a.updatedAt >= b.updatedAt ? a : b })
            for p in snapshot.playlists {
                if let cur = pls[p.id], cur.updatedAt >= p.updatedAt { continue }
                pls[p.id] = p
            }
            var referencedTrackKeys = Set<String>()
            for pl in pls.values {
                for entry in pl.entries {
                    if case .fileTreeTrack(let key) = entry.kind {
                        referencedTrackKeys.insert(key)
                    }
                }
            }
            var tracks = Dictionary(existing.fileTreeTracks.map { ($0.trackIdentityKey, $0) }, uniquingKeysWith: { a, b in a.updatedAt >= b.updatedAt ? a : b })
            for t in snapshot.fileTreeTracks where t.shouldPersist || referencedTrackKeys.contains(t.trackIdentityKey) {
                if let cur = tracks[t.trackIdentityKey], cur.updatedAt >= t.updatedAt { continue }
                tracks[t.trackIdentityKey] = t
            }
            merged = SelfHostedFileTreeSnapshot(
                version: SelfHostedFileTreeSnapshot.currentVersion,
                fileTreeTracks: tracks.values.sorted { $0.trackIdentityKey < $1.trackIdentityKey },
                playlists: pls.values.sorted { $0.updatedAt > $1.updatedAt }
            )
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(merged) else { return }
        try? data.write(to: url, options: .atomic)
    }

    /// 供自建域恢复后刷新内存缓存。
    func reloadSelfHostedScope(_ scope: ExternalLibraryScope) {
        guard case .selfHosted = scope else { return }
        blockedCorruptSelfHostedScopes.remove(scope.scopeKey)
        loadedSelfHostedScopes.remove(scope.scopeKey)
        ensureSelfHostedLoadedIfNeeded(scope: scope)
    }

    /// 清除指定自建服务器目录单曲的播放续听状态与完播标记，保留收藏、手动进度与歌单。
    func clearSelfHostedPlaybackProgress(scope: ExternalLibraryScope) {
        guard case .selfHosted = scope else { return }
        ensureSelfHostedLoadedIfNeeded(scope: scope)
        let scopeKey = scope.scopeKey
        guard var tracks = selfHostedTracksByScope[scopeKey], !tracks.isEmpty else { return }
        let playlists = selfHostedPlaylistsByScope[scopeKey] ?? []
        var referencedKeys = Set<String>()
        for pl in playlists {
            for entry in pl.entries {
                if case .fileTreeTrack(let key) = entry.kind {
                    referencedKeys.insert(key)
                }
            }
        }
        let now = Date()
        var updated: [String: LocalFileTreeTrackRecord] = [:]
        var changed = false
        for (key, var record) in tracks {
            if record.lastPlayedAt != nil || record.lastPosition != nil || record.lastDuration != nil || record.hasCompletedPlayback {
                record.lastPlayedAt = nil
                record.lastPosition = nil
                record.lastDuration = nil
                record.hasCompletedPlayback = false
                record.updatedAt = now
                changed = true
            }
            if record.shouldPersist || referencedKeys.contains(key) {
                updated[key] = record
            } else {
                changed = true
            }
        }
        guard changed else { return }
        selfHostedTracksByScope[scopeKey] = updated
        persistSelfHosted(scope: scope)
    }

    /// 完全清除指定自建服务器隔离域的内存及磁盘个人目录记录（供覆盖恢复或移除服务器时清理孤儿目录）。
    func clearSelfHostedScopeCompletely(_ scope: ExternalLibraryScope) {
        guard case .selfHosted = scope else { return }
        blockedCorruptSelfHostedScopes.remove(scope.scopeKey)
        selfHostedTracksByScope.removeValue(forKey: scope.scopeKey)
        selfHostedPlaylistsByScope.removeValue(forKey: scope.scopeKey)
        loadedSelfHostedScopes.remove(scope.scopeKey)
        if let base = selfHostedBaseURL,
           let dir = AccountStorageScope.scopeDirectory(forAccountKey: scope.scopeKey, base: base) {
            let fileURL = dir.appendingPathComponent(Self.selfHostedFileTreeFileName, isDirectory: false)
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    // MARK: - 内部私有方法

    private func upsertBaseWebWorkRecord(from work: Work, mount: SourceMountIdentity) -> LocalExternalWebWorkRecord {
        let now = Date()
        if var existing = externalWebWorks[mount.identityKey] {
            if existing.title.isEmpty { existing.title = work.title }
            if (existing.coverURLString ?? "").isEmpty, let c = mount.coverURL?.absoluteString {
                existing.coverURLString = c
            }
            if existing.catalogRJ == nil { existing.catalogRJ = mount.catalogRJ ?? work.sourceId }
            if existing.circleName.isEmpty, let c = work.resolvedExternalCircleName { existing.circleName = c }
            if existing.voiceActors.isEmpty { existing.voiceActors = work.resolvedExternalVoiceActors }
            if existing.genres.isEmpty { existing.genres = work.externalMetadata?.genres ?? [] }
            if existing.rating == nil { existing.rating = work.rateAverage2dp ?? work.externalMetadata?.rating }
            if existing.durationSeconds == nil { existing.durationSeconds = work.duration ?? work.externalMetadata?.totalDurationSeconds }
            if existing.releaseDate == nil { existing.releaseDate = work.release ?? work.externalMetadata?.releaseDate }
            if existing.ageLabel == nil { existing.ageLabel = work.age ?? work.externalMetadata?.ageRating }
            return existing
        }
        return LocalExternalWebWorkRecord(
            identityKey: mount.identityKey,
            providerID: mount.providerID,
            instanceID: mount.instanceID,
            rawWorkKey: mount.rawWorkKey,
            sourceBadge: mount.presentedBadge,
            catalogRJ: mount.catalogRJ ?? work.sourceId,
            sourcePageURLString: mount.sourcePageURL?.absoluteString ?? work.sourceUrl,
            coverURLString: mount.coverURL?.absoluteString,
            title: work.title,
            circleName: work.resolvedExternalCircleName ?? "",
            voiceActors: work.resolvedExternalVoiceActors,
            genres: work.externalMetadata?.genres ?? [],
            rating: work.rateAverage2dp ?? work.externalMetadata?.rating,
            durationSeconds: work.duration ?? work.externalMetadata?.totalDurationSeconds,
            ageLabel: work.age ?? work.externalMetadata?.ageRating,
            releaseDate: work.release ?? work.externalMetadata?.releaseDate,
            isAdultContent: (work.age ?? work.externalMetadata?.ageRating) == "R18",
            progress: nil,
            isFavourite: false,
            markedAt: nil,
            updatedAt: now,
            lastPlayedAt: nil,
            lastTrackKey: nil,
            lastTrackTitle: nil,
            lastPosition: nil,
            lastDuration: nil,
            isSourceRemoved: false
        )
    }

    private func isReferencedByPlaylist(_ stableKey: String, scope: ExternalLibraryScope) -> Bool {
        let pls: [LocalPersonalPlaylist] = switch scope {
        case .external: externalPlaylists
        case .selfHosted: selfHostedPlaylistsByScope[scope.scopeKey] ?? []
        }
        return pls.contains { $0.entries.contains { $0.stableKey == stableKey } }
    }

    private func pruneUnreferencedExternalRecords() {
        externalWebWorks = externalWebWorks.filter { key, record in
            record.shouldPersist || isReferencedByPlaylist(LocalPersonalPlaylistEntry(kind: .webWork(identityKey: key), addedAt: .distantPast).stableKey, scope: .external)
        }
        externalFileTreeTracks = externalFileTreeTracks.filter { key, record in
            record.shouldPersist || isReferencedByPlaylist(LocalPersonalPlaylistEntry(kind: .fileTreeTrack(identityKey: key), addedAt: .distantPast).stableKey, scope: .external)
        }
    }

    private func pruneUnreferencedSelfHostedRecords(scope: ExternalLibraryScope) {
        let map = selfHostedTracksByScope[scope.scopeKey] ?? [:]
        selfHostedTracksByScope[scope.scopeKey] = map.filter { key, record in
            record.shouldPersist || isReferencedByPlaylist(LocalPersonalPlaylistEntry(kind: .fileTreeTrack(identityKey: key), addedAt: .distantPast).stableKey, scope: scope)
        }
    }

    private func commitWebWorkRecord(_ record: LocalExternalWebWorkRecord) {
        let stableKey = LocalPersonalPlaylistEntry(kind: .webWork(identityKey: record.identityKey), addedAt: .distantPast).stableKey
        if record.shouldPersist || isReferencedByPlaylist(stableKey, scope: .external) {
            externalWebWorks[record.identityKey] = record
        } else {
            externalWebWorks.removeValue(forKey: record.identityKey)
        }
        persistExternal()
    }

    private func buildOrLoadFileTreeRecord(
        scope: ExternalLibraryScope,
        providerID: String,
        instanceID: String,
        twoLetterCode: String,
        directoryPath: String,
        rawWorkKey: String,
        node: TrackNode,
        selfHostedWorkID: Int?,
        artworkURLString: String? = nil
    ) -> LocalFileTreeTrackRecord? {
        guard let rawTrackKey = node.sourceTrackMount?.rawTrackKey ?? node.hash ?? (node.mediaStreamUrl ?? node.title).nilIfEmpty else {
            return nil
        }
        let key = trackIdentityKey(
            scope: scope,
            providerID: providerID,
            instanceID: instanceID,
            rawWorkKey: rawWorkKey,
            rawTrackKey: rawTrackKey
        )
        if var existing = trackRecord(scope: scope, identityKey: key) {
            if (existing.artworkURLString ?? "").isEmpty, let artworkURLString = artworkURLString?.nilIfEmpty {
                existing.artworkURLString = artworkURLString
            }
            if existing.selfHostedWorkID == nil, let selfHostedWorkID {
                existing.selfHostedWorkID = selfHostedWorkID
            }
            return existing
        }
        let now = Date()
        return LocalFileTreeTrackRecord(
            trackIdentityKey: key,
            scopeKey: scope.scopeKey,
            providerID: providerID,
            instanceID: instanceID,
            twoLetterCode: twoLetterCode,
            directoryPath: directoryPath,
            rawWorkKey: rawWorkKey,
            rawTrackKey: rawTrackKey,
            trackTitle: TrackNodeFileStyle.displayTitle(for: node),
            fileExt: URL(fileURLWithPath: node.title).pathExtension,
            fileSize: node.size,
            durationSeconds: node.duration,
            progress: nil,
            isFavourite: false,
            markedAt: nil,
            updatedAt: now,
            lastPlayedAt: nil,
            lastPosition: nil,
            lastDuration: node.duration,
            isSourceRemoved: false,
            selfHostedWorkID: selfHostedWorkID,
            selfHostedTrackHash: node.hash,
            mediaStreamUrl: LocalFileTreeTrackRecord.strippedSignedStreamURL(node.mediaStreamUrl),
            artworkURLString: artworkURLString?.nilIfEmpty
        )
    }

    private func commitFileTreeRecord(_ record: LocalFileTreeTrackRecord, scope: ExternalLibraryScope) {
        let stableKey = LocalPersonalPlaylistEntry(kind: .fileTreeTrack(identityKey: record.trackIdentityKey), addedAt: .distantPast).stableKey
        let keep = record.shouldPersist || isReferencedByPlaylist(stableKey, scope: scope)
        switch scope {
        case .external:
            if keep {
                externalFileTreeTracks[record.trackIdentityKey] = record
            } else {
                externalFileTreeTracks.removeValue(forKey: record.trackIdentityKey)
            }
            persistExternal()
        case .selfHosted:
            ensureSelfHostedLoadedIfNeeded(scope: scope)
            var map = selfHostedTracksByScope[scope.scopeKey] ?? [:]
            if keep {
                map[record.trackIdentityKey] = record
            } else {
                map.removeValue(forKey: record.trackIdentityKey)
            }
            selfHostedTracksByScope[scope.scopeKey] = map
            persistSelfHosted(scope: scope)
        }
    }

    private func mutatePlaylist(
        id: UUID,
        scope: ExternalLibraryScope,
        _ update: (inout LocalPersonalPlaylist) -> Void
    ) {
        switch scope {
        case .external:
            guard let idx = externalPlaylists.firstIndex(where: { $0.id == id }) else { return }
            update(&externalPlaylists[idx])
            persistExternal()
        case .selfHosted:
            ensureSelfHostedLoadedIfNeeded(scope: scope)
            var list = selfHostedPlaylistsByScope[scope.scopeKey] ?? []
            guard let idx = list.firstIndex(where: { $0.id == id }) else { return }
            update(&list[idx])
            selfHostedPlaylistsByScope[scope.scopeKey] = list
            persistSelfHosted(scope: scope)
        }
    }

    private func removePlaylistEntries(matching kind: LocalPersonalPlaylistEntry.Kind, in scope: ExternalLibraryScope) {
        let targetKey = LocalPersonalPlaylistEntry(kind: kind, addedAt: Date()).stableKey
        switch scope {
        case .external:
            for idx in externalPlaylists.indices {
                externalPlaylists[idx].entries.removeAll { $0.stableKey == targetKey }
            }
        case .selfHosted:
            var list = selfHostedPlaylistsByScope[scope.scopeKey] ?? []
            for idx in list.indices {
                list[idx].entries.removeAll { $0.stableKey == targetKey }
            }
            selfHostedPlaylistsByScope[scope.scopeKey] = list
        }
    }

    private func loadExternalFromDisk() {
        guard let dir = externalDirectoryURL else { return }
        let url = dir.appendingPathComponent(Self.externalSnapshotFileName, isDirectory: false)
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), !data.isEmpty else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let snap: ExternalPersonalLibrarySnapshot
        do {
            let decoded = try ExternalPersonalLibrarySnapshot.decodeCheckingRecovery(from: data, using: decoder)
            if decoded.hadLossyRecovery {
                NeiroLogger(category: "ExternalLibrary").error("外源个人库存在损坏字段，已备份原始文件")
                Self.preserveCorruptSnapshotCopy(at: url, data: data)
                if decoded.snapshot.isEmpty {
                    externalPersistBlockedByCorruptLoad = true
                    return
                }
            }
            snap = decoded.snapshot
        } catch {
            NeiroLogger(category: "ExternalLibrary").error("外源个人库解码失败，已保留损坏副本并拒绝空写覆盖：\(error.localizedDescription)")
            Self.preserveCorruptSnapshotCopy(at: url, data: data)
            externalPersistBlockedByCorruptLoad = true
            return
        }
        externalPersistBlockedByCorruptLoad = false
        externalWebWorks = Dictionary(snap.webWorks.map { ($0.identityKey, $0) }, uniquingKeysWith: { a, b in a.updatedAt >= b.updatedAt ? a : b })
        externalFileTreeTracks = Dictionary(snap.fileTreeTracks.map { ($0.trackIdentityKey, $0) }, uniquingKeysWith: { a, b in a.updatedAt >= b.updatedAt ? a : b })
        externalPlaylists = snap.playlists.sorted { $0.updatedAt > $1.updatedAt }
        externalDailyStats = Dictionary(snap.dailyStats.map { ($0.dayKey, $0) }, uniquingKeysWith: { a, b in a.merged(with: b) })
        externalDailySessions = Dictionary(grouping: snap.dailySessions, by: \.statisticalDay)
        reconcileLoadedExternalDailyStats()
    }

    private func persistExternal() {
        guard !externalPersistBlockedByCorruptLoad else { return }
        guard let dir = externalDirectoryURL else { return }
        let snap = exportExternalSnapshot()
        Self.writeExternalSnapshot(snap, toDirectory: dir)
    }

    private func persistSelfHosted(scope: ExternalLibraryScope) {
        guard !blockedCorruptSelfHostedScopes.contains(scope.scopeKey) else { return }
        guard case .selfHosted = scope,
              let dir = AccountStorageScope.scopeDirectory(forAccountKey: scope.scopeKey, base: selfHostedBaseURL) else { return }
        let tracks = (selfHostedTracksByScope[scope.scopeKey] ?? [:]).values.sorted { $0.trackIdentityKey < $1.trackIdentityKey }
        let pls = selfHostedPlaylistsByScope[scope.scopeKey] ?? []
        let snap = SelfHostedFileTreeSnapshot(
            version: SelfHostedFileTreeSnapshot.currentVersion,
            fileTreeTracks: tracks,
            playlists: pls
        )
        Self.writeSelfHostedSnapshot(snap, toDirectory: dir, overwriteExisting: true)
    }

    nonisolated private static func preserveCorruptSnapshotCopy(at url: URL, data: Data) {
        let dir = url.deletingLastPathComponent()
        let baseName = url.deletingPathExtension().lastPathComponent
        let backupURL = dir.appendingPathComponent("\(baseName).corrupt.json", isDirectory: false)
        try? data.write(to: backupURL, options: .atomic)
    }

    nonisolated private static func writeExternalSnapshot(_ snapshot: ExternalPersonalLibrarySnapshot, toDirectory directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(externalSnapshotFileName, isDirectory: false)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(snapshot) else { return }
        try? data.write(to: url, options: .atomic)
    }
}

private extension String {
    var nilIfEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
