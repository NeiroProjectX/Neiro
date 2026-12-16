import Foundation
import Observation

extension Notification.Name {
    static let localAudioLibraryDidChange = Notification.Name("neiro.localAudioLibraryDidChange")
}

/// 管理设备上独立存储的本地音频作品清单、封面持久化、同番号合并及物理移除。
/// 作品文件独立存放于 `Application Support/NeiroLocalLibrary/Works/<UUID>/`，不受试听缓存清理影响。
@Observable
@MainActor
final class LocalAudioLibraryStore {
    static let shared = LocalAudioLibraryStore()

    private(set) var works: [LocalWorkRecord] = []
    private(set) var refreshingWorkIDs: Set<Int> = []
    @ObservationIgnored let rootDirectoryURL: URL?
    @ObservationIgnored let worksDirectoryURL: URL?
    @ObservationIgnored let manifestURL: URL?
    @ObservationIgnored let importInboxDirectoryURL: URL?
    @ObservationIgnored private let fileManager: FileManager
    @ObservationIgnored private var isManifestCorruptOrUnreadable = false
    @ObservationIgnored private var attemptedMetadataBackfillUntil: [String: Date] = [:]
    @ObservationIgnored private var backfillingMetadataUUIDs: Set<UUID> = []

    init(rootDirectoryURL: URL? = nil, fileManager: FileManager = .default) {
        self.fileManager = fileManager
        let resolvedRoot: URL? = rootDirectoryURL ?? Self.defaultRootDirectory(fileManager: fileManager)
        self.rootDirectoryURL = resolvedRoot
        self.worksDirectoryURL = resolvedRoot?.appendingPathComponent(LocalAudioSource.worksFolderName, isDirectory: true)
        self.manifestURL = resolvedRoot?.appendingPathComponent("manifest_v1.json", isDirectory: false)
        self.importInboxDirectoryURL = Self.defaultInboxDirectory(fileManager: fileManager)
        ensureDirectories()
        loadManifest()
    }

    nonisolated static func defaultRootDirectory(fileManager: FileManager = .default) -> URL? {
        guard let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return base.appendingPathComponent(LocalAudioSource.libraryFolderName, isDirectory: true)
    }

    nonisolated static func defaultInboxDirectory(fileManager: FileManager = .default) -> URL? {
        guard let docs = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return nil
        }
        return docs.appendingPathComponent(LocalAudioSource.importInboxFolderName, isDirectory: true)
    }

    var totalBytes: Int64 {
        works.reduce(Int64(0)) { partial, item in
            let (sum, overflow) = partial.addingReportingOverflow(item.totalBytes)
            return overflow ? Int64.max : sum
        }
    }

    var totalTracksCount: Int {
        works.reduce(0) { $0 + $1.audioTrackCount }
    }

    /// 扫描 `文件 App → 我的 iPhone → Neiro → Import` 中的可导入压缩包与目录。
    func pendingInboxItems() -> [URL] {
        Self.scanPendingInboxItems(in: importInboxDirectoryURL, fileManager: fileManager)
    }

    func pendingInboxItemsAsync() async -> [URL] {
        let inbox = importInboxDirectoryURL
        return await Task.detached(priority: .utility) {
            Self.scanPendingInboxItems(in: inbox, fileManager: FileManager.default)
        }.value
    }

    private nonisolated static func scanPendingInboxItems(in inbox: URL?,
                                                          fileManager: FileManager) -> [URL] {
        guard let inbox else { return [] }
        if !fileManager.fileExists(atPath: inbox.path) {
            try? fileManager.createDirectory(at: inbox, withIntermediateDirectories: true)
            return []
        }
        guard let items = try? fileManager.contentsOfDirectory(
            at: inbox,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return items.filter { url in
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if values?.isSymbolicLink == true { return false }
            if values?.isDirectory == true { return true }
            let ext = LocalAudioSource.normalizedExtension(for: url)
            if LocalAudioSource.isPlayableAudioExtension(ext)
                || LocalAudioArchiveVolumePlanner.isRecognizedArchiveOrVolumeName(url.lastPathComponent) {
                return true
            }
            return LocalAudioArchiveVolumePlanner.sniffArchiveFormatExtension(at: url) != nil
        }.sorted {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }
    }

    func record(forWorkID workID: Int) -> LocalWorkRecord? {
        works.first { $0.effectiveWorkID == workID }
    }

    func record(forLocalUUID uuid: UUID) -> LocalWorkRecord? {
        works.first { $0.localUUID == uuid }
    }

    func existingRecord(forRJCode rjCode: String?) -> LocalWorkRecord? {
        guard let normalized = rjCode.flatMap({ LocalWorkMetadataResolver.extractRJCode(from: $0) }) else {
            return nil
        }
        return works.first { $0.rjCode?.uppercased() == normalized.uppercased() }
    }

    /// 识别未绑定 RJ 的重复本地作品（规范化标题 + 音轨数 + 总字节数完全一致）。
    func existingDuplicateRecord(fallbackTitle: String,
                                 audioTrackCount: Int,
                                 totalBytes: Int64) -> LocalWorkRecord? {
        guard audioTrackCount > 0, totalBytes > 0 else { return nil }
        let targetKey = fallbackTitle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !targetKey.isEmpty else { return nil }
        return works.first { record in
            let titleMatch = record.localFallbackTitle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == targetKey
                || record.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == targetKey
            return titleMatch
                && record.audioTrackCount == audioTrackCount
                && record.totalBytes == totalBytes
        }
    }

    func trackNodes(forWorkID workID: Int) -> [TrackNode] {
        guard let record = record(forWorkID: workID),
              let worksDir = worksDirectoryURL else {
            return []
        }
        return record.toTrackNodes(worksRootURL: worksDir)
    }

    func coverURL(forWorkID workID: Int) -> URL? {
        guard let record = record(forWorkID: workID),
              let worksDir = worksDirectoryURL else {
            return nil
        }
        return record.coverURL(worksRootURL: worksDir)
    }

    func sortedWorkItems(order: LocalWorksOrder,
                         sort: WorkSort,
                         query: String,
                         subtitleOnly: Bool) -> [(work: Work, coverURL: URL?)] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = works.filter { record in
            if subtitleOnly && record.subtitleCount <= 0 { return false }
            guard !trimmed.isEmpty else { return true }
            if record.title.lowercased().contains(trimmed) { return true }
            if let rj = record.rjCode?.lowercased(), rj.contains(trimmed) { return true }
            if let circle = record.circleName?.lowercased(), circle.contains(trimmed) { return true }
            if record.voiceActors.contains(where: { $0.lowercased().contains(trimmed) }) { return true }
            if record.tagNames.contains(where: { $0.lowercased().contains(trimmed) }) { return true }
            return false
        }
        let ascending = sort == .asc
        let sorted = filtered.sorted { lhs, rhs in
            let comparison: ComparisonResult
            switch order {
            case .importedAt:
                comparison = lhs.importedAt == rhs.importedAt
                    ? .orderedSame
                    : (lhs.importedAt < rhs.importedAt ? .orderedAscending : .orderedDescending)
            case .title:
                comparison = lhs.title.localizedStandardCompare(rhs.title)
            case .totalBytes:
                comparison = lhs.totalBytes == rhs.totalBytes
                    ? .orderedSame
                    : (lhs.totalBytes < rhs.totalBytes ? .orderedAscending : .orderedDescending)
            case .duration:
                comparison = lhs.totalDurationSeconds == rhs.totalDurationSeconds
                    ? .orderedSame
                    : (lhs.totalDurationSeconds < rhs.totalDurationSeconds ? .orderedAscending : .orderedDescending)
            }
            if comparison == .orderedSame {
                return lhs.importedAt > rhs.importedAt
            }
            return ascending ? (comparison == .orderedAscending) : (comparison == .orderedDescending)
        }
        let worksDir = worksDirectoryURL
        return sorted.map { record in
            let url = worksDir.flatMap { record.coverURL(worksRootURL: $0) }
            return (work: record.toWork(), coverURL: url)
        }
    }

    // MARK: - 入库与同 RJ 合并

    /// 将暂存目录中的解压/复制结果正式写入本地作品库；若相同 RJ 已存在且要求合并，则并入既有作品目录树。
    @discardableResult
    func commitPreparedImport(localUUID: UUID,
                              stagedWorkDirectoryURL: URL,
                              fallbackTitle: String,
                              metadata: LocalDLsiteMetadata?,
                              mergeIntoExistingRJ: Bool = true) async throws -> LocalWorkRecord {
        guard let worksDirectoryURL else {
            throw CocoaError(.fileNoSuchFile)
        }
        recoverManifestIfNeeded()

        if mergeIntoExistingRJ,
           let rj = metadata?.rjCode,
           let initialTarget = existingRecord(forRJCode: rj) {
            let targetUUID = initialTarget.localUUID
            let existingWorkDir = initialTarget.workDirectoryURL(worksRootURL: worksDirectoryURL)
            let existingFilesDir = initialTarget.filesDirectoryURL(worksRootURL: worksDirectoryURL)
            let stagedFilesDir = stagedWorkDirectoryURL.appendingPathComponent("Files", isDirectory: true)
            let editionName = LocalAudioSource.isIgnoredJunkComponent(fallbackTitle) ? "Imported" : fallbackTitle
            try await Task.detached(priority: .userInitiated) {
                try Self.mergeFilesRecursive(
                    from: stagedFilesDir,
                    into: existingFilesDir,
                    preferredSubfolderName: editionName
                )
            }.value

            var targetRecord = record(forLocalUUID: targetUUID) ?? initialTarget
            let existedInLibrary = record(forLocalUUID: targetUUID) != nil
            guard existedInLibrary else {
                // 原合并目标在并发写入期间已被删除，不复活已删除作品。
                try? fileManager.removeItem(at: stagedWorkDirectoryURL)
                return targetRecord
            }
            if let metadata {
                let previousCoverURL = targetRecord.coverURL(worksRootURL: worksDirectoryURL)
                targetRecord.applyDLsiteMetadata(metadata)
                saveRemoteCoverIfNeeded(metadata.downloadedCoverData,
                                        into: existingWorkDir,
                                        updating: &targetRecord)
                if let previousCoverURL {
                    ImageMemoryCache.shared.removeImages(for: previousCoverURL)
                    await ImageDiskCache.shared.remove(previousCoverURL)
                }
            }
            let scan = await LocalWorkMetadataResolver.scanDirectory(
                workDirectoryURL: existingWorkDir,
                filesDirectoryURL: existingFilesDir,
                fallbackTitle: targetRecord.localFallbackTitle
            )
            targetRecord.tree = scan.tree
            targetRecord.totalBytes = scan.totalBytes
            targetRecord.totalDurationSeconds = scan.totalDurationSeconds
            targetRecord.audioTrackCount = scan.audioTrackCount
            targetRecord.subtitleCount = scan.subtitleCount
            targetRecord.skippedUnsupportedAudioCount = scan.skippedUnsupportedAudioCount
            if targetRecord.localCoverRelativePath == nil {
                targetRecord.localCoverRelativePath = scan.bestLocalCoverRelativePath
            }
            targetRecord.importedAt = Date()

            try? fileManager.removeItem(at: stagedWorkDirectoryURL)
            replaceOrInsert(targetRecord)
            saveManifestAndNotify()
            return targetRecord
        }

        let targetWorkDir = worksDirectoryURL.appendingPathComponent(localUUID.uuidString, isDirectory: true)
        try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            if fm.fileExists(atPath: targetWorkDir.path) {
                try? fm.removeItem(at: targetWorkDir)
            }
            try fm.createDirectory(at: worksDirectoryURL, withIntermediateDirectories: true)
            try fm.moveItem(at: stagedWorkDirectoryURL, to: targetWorkDir)
        }.value

        let filesDir = targetWorkDir.appendingPathComponent("Files", isDirectory: true)
        let scan = await LocalWorkMetadataResolver.scanDirectory(
            workDirectoryURL: targetWorkDir,
            filesDirectoryURL: filesDir,
            fallbackTitle: fallbackTitle
        )
        var record = LocalWorkRecord(
            localUUID: localUUID,
            title: metadata?.title?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyOrNil ?? scan.fallbackTitle,
            localFallbackTitle: scan.fallbackTitle,
            rjCode: metadata?.rjCode,
            importedAt: Date(),
            totalBytes: scan.totalBytes,
            totalDurationSeconds: scan.totalDurationSeconds,
            audioTrackCount: scan.audioTrackCount,
            subtitleCount: scan.subtitleCount,
            skippedUnsupportedAudioCount: scan.skippedUnsupportedAudioCount,
            localCoverRelativePath: scan.bestLocalCoverRelativePath,
            remoteCoverURLString: metadata?.remoteCoverURLString,
            circleName: nil,
            voiceActors: [],
            tagNames: [],
            releaseDate: nil,
            price: nil,
            officialPrice: nil,
            isOnSale: nil,
            discountRate: nil,
            ageRating: nil,
            rating: nil,
            rateCount: nil,
            dlCount: nil,
            tree: scan.tree
        )
        if let metadata {
            record.applyDLsiteMetadata(metadata)
            saveRemoteCoverIfNeeded(metadata.downloadedCoverData, into: targetWorkDir, updating: &record)
        }
        replaceOrInsert(record)
        saveManifestAndNotify()
        return record
    }

    // MARK: - 重新匹配 / 解除关联 / 刷新

    /// 更新指定本地作品的 RJ 关联；传入 `nil` 则解除关联并退回「本地作品」。
    func rematchWork(workID: Int,
                     metadata: LocalDLsiteMetadata?) throws -> LocalWorkRecord? {
        recoverManifestIfNeeded()
        guard let index = works.firstIndex(where: { $0.effectiveWorkID == workID }),
              let worksDirectoryURL else {
            return nil
        }
        var updated = works[index]
        clearMetadataBackfillAttempt(for: updated.localUUID)
        let workDir = updated.workDirectoryURL(worksRootURL: worksDirectoryURL)
        let cachedRemoteCover = workDir.appendingPathComponent("dlsite_cover.jpg", isDirectory: false)
        if let metadata {
            let switchingRJ = updated.rjCode?.uppercased() != metadata.rjCode.uppercased()
            updated.applyDLsiteMetadata(metadata)
            if metadata.downloadedCoverData != nil {
                saveRemoteCoverIfNeeded(metadata.downloadedCoverData, into: workDir, updating: &updated)
            } else if switchingRJ && updated.localCoverRelativePath == "dlsite_cover.jpg" {
                clearRemoteCoverFile(at: cachedRemoteCover)
                updated.localCoverRelativePath = restoreLocalFallbackCoverPath(in: updated, workDir: workDir)
            }
        } else {
            updated.clearRJAssociation()
            if updated.localCoverRelativePath == "dlsite_cover.jpg" {
                clearRemoteCoverFile(at: cachedRemoteCover)
                updated.localCoverRelativePath = restoreLocalFallbackCoverPath(in: updated, workDir: workDir)
            }
        }
        works[index] = updated
        saveManifestAndNotify()
        return updated
    }

    func refreshWork(workID: Int) async -> LocalWorkRecord? {
        recoverManifestIfNeeded()
        guard !refreshingWorkIDs.contains(workID) else {
            return record(forWorkID: workID)
        }
        guard let index = works.firstIndex(where: { $0.effectiveWorkID == workID }),
              let worksDirectoryURL else {
            return nil
        }
        refreshingWorkIDs.insert(workID)
        defer { refreshingWorkIDs.remove(workID) }
        let initial = works[index]
        clearMetadataBackfillAttempt(for: initial.localUUID)
        let initialRJ = initial.rjCode
        let workDir = initial.workDirectoryURL(worksRootURL: worksDirectoryURL)
        let filesDir = initial.filesDirectoryURL(worksRootURL: worksDirectoryURL)

        let scan = await LocalWorkMetadataResolver.scanDirectory(
            workDirectoryURL: workDir,
            filesDirectoryURL: filesDir,
            fallbackTitle: initial.localFallbackTitle
        )
        let freshMetadata: LocalDLsiteMetadata?
        if let rj = initialRJ, !APIClient.isPureOfflineMode {
            freshMetadata = try? await LocalWorkMetadataResolver.fetchDLsiteMetadata(for: rj, forceRefresh: true)
        } else {
            freshMetadata = nil
        }

        guard let latestIndex = works.firstIndex(where: { $0.localUUID == initial.localUUID }) else {
            return nil
        }
        var current = works[latestIndex]
        current.tree = scan.tree
        current.totalBytes = scan.totalBytes
        current.totalDurationSeconds = scan.totalDurationSeconds
        current.audioTrackCount = scan.audioTrackCount
        current.subtitleCount = scan.subtitleCount
        current.skippedUnsupportedAudioCount = scan.skippedUnsupportedAudioCount
        let hadPollutedPlaceholder = ExternalDLsiteArtwork.isPlaceholderImageURLString(current.remoteCoverURLString)
        if current.localCoverRelativePath == nil || (hadPollutedPlaceholder && current.localCoverRelativePath == "dlsite_cover.jpg") {
            if hadPollutedPlaceholder && current.localCoverRelativePath == "dlsite_cover.jpg" {
                let dlsiteCover = workDir.appendingPathComponent("dlsite_cover.jpg", isDirectory: false)
                clearRemoteCoverFile(at: dlsiteCover)
                await ImageDiskCache.shared.remove(dlsiteCover)
            }
            current.localCoverRelativePath = scan.bestLocalCoverRelativePath
        }

        if current.rjCode == initialRJ {
            if let freshMetadata {
                current.applyDLsiteMetadata(freshMetadata)
                saveRemoteCoverIfNeeded(freshMetadata.downloadedCoverData, into: workDir, updating: &current)
                if freshMetadata.downloadedCoverData != nil {
                    await ImageDiskCache.shared.remove(workDir.appendingPathComponent("dlsite_cover.jpg", isDirectory: false))
                }
            } else if hadPollutedPlaceholder {
                current.remoteCoverURLString = nil
            }
        }
        works[latestIndex] = current
        saveManifestAndNotify()
        return current
    }

    /// 本地作品缺少音轨时长（`totalDurationSeconds == 0`）时，打开详情时在后台补齐并持久化。
    func backfillMissingDurationsIfNeeded(workID: Int) async {
        guard let index = works.firstIndex(where: { $0.effectiveWorkID == workID }),
              let worksDirectoryURL else {
            return
        }
        let current = works[index]
        guard current.audioTrackCount > 0, current.totalDurationSeconds <= 0 else { return }
        let workDir = current.workDirectoryURL(worksRootURL: worksDirectoryURL)
        let filesDir = current.filesDirectoryURL(worksRootURL: worksDirectoryURL)
        let scan = await LocalWorkMetadataResolver.scanDirectory(
            workDirectoryURL: workDir,
            filesDirectoryURL: filesDir,
            fallbackTitle: current.localFallbackTitle
        )
        guard scan.totalDurationSeconds > 0,
              let latestIndex = works.firstIndex(where: { $0.localUUID == current.localUUID }) else {
            return
        }
        works[latestIndex].tree = scan.tree
        works[latestIndex].totalDurationSeconds = scan.totalDurationSeconds
        works[latestIndex].totalBytes = scan.totalBytes
        saveManifestAndNotify()
    }

    /// 本地作品绑定了 RJ 但缺失声优、评分、评论数或销量时，打开详情页在后台静默补全一次；同会话同编号防重复请求。
    func backfillMissingDLsiteMetadataIfNeeded(
        workID: Int,
        fetcher: @Sendable (String) async throws -> LocalDLsiteMetadata? = {
            try await LocalWorkMetadataResolver.fetchDLsiteMetadata(for: $0, forceRefresh: true)
        }
    ) async {
        guard !APIClient.isPureOfflineMode,
              !refreshingWorkIDs.contains(workID),
              let index = works.firstIndex(where: { $0.effectiveWorkID == workID }),
              let worksDirectoryURL else {
            return
        }
        let initial = works[index]
        guard initial.needsDLsiteMetadataBackfill,
              let rj = initial.rjCode?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rj.isEmpty else {
            return
        }
        let attemptKey = "\(initial.localUUID.uuidString)|\(rj.uppercased())"
        let now = Date()
        if let until = attemptedMetadataBackfillUntil[attemptKey], now < until {
            return
        }
        guard !backfillingMetadataUUIDs.contains(initial.localUUID) else {
            return
        }
        backfillingMetadataUUIDs.insert(initial.localUUID)
        defer { backfillingMetadataUUIDs.remove(initial.localUUID) }

        guard let fresh = try? await fetcher(rj) else {
            // 网络超时、代理未连或限流返回 nil 时仅短时退避，不永久锁死本会话的补全机会。
            attemptedMetadataBackfillUntil[attemptKey] = Date().addingTimeInterval(60)
            return
        }
        attemptedMetadataBackfillUntil[attemptKey] = .distantFuture
        guard let latestIndex = works.firstIndex(where: { $0.localUUID == initial.localUUID }),
              works[latestIndex].rjCode?.uppercased() == rj.uppercased() else {
            return
        }
        var current = works[latestIndex]
        let workDir = current.workDirectoryURL(worksRootURL: worksDirectoryURL)
        let changed = current.mergingDLsiteMetadata(fresh)
        let prevCover = current.localCoverRelativePath
        if fresh.downloadedCoverData != nil {
            saveRemoteCoverIfNeeded(fresh.downloadedCoverData, into: workDir, updating: &current)
        }
        guard changed || current.localCoverRelativePath != prevCover else { return }
        works[latestIndex] = current
        saveManifestAndNotify()
    }

    private func clearMetadataBackfillAttempt(for uuid: UUID) {
        let prefix = "\(uuid.uuidString)|"
        attemptedMetadataBackfillUntil = attemptedMetadataBackfillUntil.filter { !$0.key.hasPrefix(prefix) }
    }

    // MARK: - 删除与清空

    func deleteWork(workID: Int) async {
        recoverManifestIfNeeded()
        guard let record = record(forWorkID: workID) else { return }
        await deleteRecords([record])
    }

    func clearAllWorks() async {
        recoverManifestIfNeeded()
        let targets = works
        guard !targets.isEmpty else { return }
        await deleteRecords(targets)
    }

    private func deleteRecords(_ targets: [LocalWorkRecord]) async {
        guard let worksDirectoryURL else { return }
        let targetIDs = Set(targets.map(\.localUUID))

        let player = AudioPlayerService.shared
        if let activeTrack = player.currentTrack,
           activeTrack.mediaRoute.isLocal,
           let activeWorkID = activeTrack.workId,
           targets.contains(where: { $0.effectiveWorkID == activeWorkID || $0.legacyRJNumericID == activeWorkID }) {
            player.stop()
            player.clearCurrentTrack()
            await player.waitForPendingPersistence()
        }

        // 所有本地作品均使用专属负 ID，移除时无条件清理对应续播快照，避免「继续收听」出现残留或跳入主站。
        for record in targets {
            _ = await player.privacyClearWork(workID: record.effectiveWorkID)
            if let legacyID = record.legacyRJNumericID {
                await player.clearStaleLocalPlaybackHistoryIfMatchesLocalTrack(workID: legacyID)
            }
        }

        var directoriesToRemove: [URL] = []
        for record in targets {
            if let coverURL = record.coverURL(worksRootURL: worksDirectoryURL) {
                ImageMemoryCache.shared.removeImages(for: coverURL)
                await ImageDiskCache.shared.remove(coverURL)
            }
            directoriesToRemove.append(record.workDirectoryURL(worksRootURL: worksDirectoryURL))
        }
        works.removeAll { targetIDs.contains($0.localUUID) }
        saveManifestAndNotify()
        await Task.detached(priority: .utility) {
            let fm = FileManager.default
            for dir in directoriesToRemove {
                try? fm.removeItem(at: dir)
            }
        }.value
        purgeOrphanWorkDirectories()
    }

    // MARK: - 磁盘与内部辅助

    private func saveRemoteCoverIfNeeded(_ data: Data?,
                                         into workDirectoryURL: URL,
                                         updating record: inout LocalWorkRecord) {
        guard let data, !data.isEmpty else { return }
        let coverFileURL = workDirectoryURL.appendingPathComponent("dlsite_cover.jpg", isDirectory: false)
        if (try? data.write(to: coverFileURL, options: .atomic)) != nil {
            record.localCoverRelativePath = "dlsite_cover.jpg"
            ImageMemoryCache.shared.removeImages(for: coverFileURL)
            Task {
                await ImageDiskCache.shared.remove(coverFileURL)
            }
        }
    }

    private func clearRemoteCoverFile(at coverFileURL: URL) {
        try? fileManager.removeItem(at: coverFileURL)
        ImageMemoryCache.shared.removeImages(for: coverFileURL)
        Task {
            await ImageDiskCache.shared.remove(coverFileURL)
        }
    }

    private func restoreLocalFallbackCoverPath(in record: LocalWorkRecord, workDir: URL) -> String? {
        if let existingFallback = record.firstImageRelativePath(in: record.tree) {
            return "Files/\(existingFallback)"
        }
        if fileManager.fileExists(atPath: workDir.appendingPathComponent("embedded_cover.jpg").path) {
            return "embedded_cover.jpg"
        }
        return nil
    }

    private nonisolated static func mergeFilesRecursive(
        from sourceDir: URL,
        into targetDir: URL,
        preferredSubfolderName: String,
        rootTargetDir: URL? = nil,
        relativeSubpath: [String] = [],
        fileManager: FileManager = .default
    ) throws {
        let rootTarget = rootTargetDir ?? targetDir
        try fileManager.createDirectory(at: targetDir, withIntermediateDirectories: true)
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey]
        let items = (try? fileManager.contentsOfDirectory(
            at: sourceDir,
            includingPropertiesForKeys: keys,
            options: []
        )) ?? []

        for item in items {
            let itemValues = try? item.resourceValues(forKeys: Set(keys))
            let isSourceDir = itemValues?.isDirectory == true
            let dest = targetDir.appendingPathComponent(item.lastPathComponent, isDirectory: isSourceDir)

            var isDestDir: ObjCBool = false
            let destExists = fileManager.fileExists(atPath: dest.path, isDirectory: &isDestDir)
            if !destExists {
                try fileManager.moveItem(at: item, to: dest)
                continue
            }

            if isSourceDir && isDestDir.boolValue {
                // 同名目录递归下沉合并子项，避免将整套目录再次包裹移动导致重复占用体积。
                try mergeFilesRecursive(
                    from: item,
                    into: dest,
                    preferredSubfolderName: preferredSubfolderName,
                    rootTargetDir: rootTarget,
                    relativeSubpath: relativeSubpath + [item.lastPathComponent],
                    fileManager: fileManager
                )
                try? fileManager.removeItem(at: item)
                continue
            }

            if !isSourceDir && !isDestDir.boolValue {
                let sourceSize = Int64(itemValues?.fileSize ?? -1)
                let destSize = Int64((try? dest.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? -2)
                if sourceSize >= 0 && sourceSize == destSize {
                    // 同路径且字节数一致的重复文件直接跳过并清理暂存副本。
                    try? fileManager.removeItem(at: item)
                    continue
                }
            }

            // 同路径但字节大小不同的版本文件（如不同音质版本）归入独立子目录保留。
            let sanitizedEdition = preferredSubfolderName
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: ":", with: "_")
            let editionFolderName = (sanitizedEdition.isEmpty || sanitizedEdition == "." || sanitizedEdition == "..")
                ? "Imported"
                : sanitizedEdition
            var fallbackParent = rootTarget.appendingPathComponent(editionFolderName, isDirectory: true)
            for component in relativeSubpath {
                fallbackParent.appendPathComponent(component, isDirectory: true)
            }
            try fileManager.createDirectory(at: fallbackParent, withIntermediateDirectories: true)
            let fallbackDest = fallbackParent.appendingPathComponent(item.lastPathComponent, isDirectory: isSourceDir)
            if fileManager.fileExists(atPath: fallbackDest.path) {
                try? fileManager.removeItem(at: fallbackDest)
            }
            try fileManager.moveItem(at: item, to: fallbackDest)
        }
    }

    private func replaceOrInsert(_ record: LocalWorkRecord) {
        if let idx = works.firstIndex(where: { $0.localUUID == record.localUUID }) {
            works[idx] = record
        } else {
            works.insert(record, at: 0)
        }
    }

    private func ensureDirectories() {
        if let worksDirectoryURL {
            try? fileManager.createDirectory(at: worksDirectoryURL, withIntermediateDirectories: true)
        }
        if let importInboxDirectoryURL {
            try? fileManager.createDirectory(at: importInboxDirectoryURL, withIntermediateDirectories: true)
        }
    }

    private func recoverManifestIfNeeded() {
        guard isManifestCorruptOrUnreadable,
              let manifestURL,
              let data = try? Data(contentsOf: manifestURL, options: .mappedIfSafe),
              let decoded = try? JSONDecoder().decode([LocalWorkRecord].self, from: data) else {
            return
        }
        isManifestCorruptOrUnreadable = false
        works = decoded
        NotificationCenter.default.post(name: .localAudioLibraryDidChange, object: nil)
    }

    private func loadManifest() {
        guard let manifestURL else {
            works = []
            return
        }
        guard fileManager.fileExists(atPath: manifestURL.path) else {
            isManifestCorruptOrUnreadable = false
            works = []
            purgeOrphanWorkDirectories()
            return
        }
        guard let data = try? Data(contentsOf: manifestURL, options: .mappedIfSafe),
              let decoded = try? JSONDecoder().decode([LocalWorkRecord].self, from: data) else {
            // 清单存在但读取或解码失败时保留 Works 目录并禁止空清单覆写，防止误删既有曲库。
            isManifestCorruptOrUnreadable = true
            works = []
            return
        }
        isManifestCorruptOrUnreadable = false
        works = decoded
        purgeOrphanWorkDirectories()
    }

    /// 后台清扫 `Works/` 中不在 `manifest_v1.json` 内的孤儿目录（保护 60 秒内刚创建的目录防止并发写入误伤）。
    func purgeOrphanWorkDirectories() {
        guard !isManifestCorruptOrUnreadable, let worksDirectoryURL else { return }
        let knownFolderNames = Set(works.map { $0.localUUID.uuidString })
        Task.detached(priority: .utility) {
            let fm = FileManager.default
            guard let items = try? fm.contentsOfDirectory(
                at: worksDirectoryURL,
                includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
                options: []
            ) else { return }
            let cutoff = Date().addingTimeInterval(-60)
            for item in items {
                let name = item.lastPathComponent
                guard !knownFolderNames.contains(name) else { continue }
                let values = try? item.resourceValues(forKeys: [.contentModificationDateKey])
                if let modified = values?.contentModificationDate, modified > cutoff {
                    continue
                }
                try? fm.removeItem(at: item)
            }
        }
    }

    private func saveManifestAndNotify() {
        if !isManifestCorruptOrUnreadable,
           let manifestURL,
           let rootDirectoryURL {
            try? fileManager.createDirectory(at: rootDirectoryURL, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            if let data = try? encoder.encode(works) {
                try? data.write(to: manifestURL, options: .atomic)
            }
        }
        NotificationCenter.default.post(name: .localAudioLibraryDidChange, object: nil)
    }
}

private extension String {
    var nonEmptyOrNil: String? { isEmpty ? nil : self }
}
