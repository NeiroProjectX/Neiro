import Foundation
import Observation

// MARK: - 导入过程与确认数据模型

struct LocalAudioImportProgress: Sendable, Equatable {
    let itemName: String
    let queueIndex: Int
    let queueTotal: Int
    let decodedBytes: Int64
    let estimatedTotalBytes: Int64
    let audioCount: Int
    let subtitleCount: Int
    let filteredCount: Int
    let currentMemberPath: String
    let availableFreeBytes: Int64

    var fraction: Double? {
        guard estimatedTotalBytes > 0, decodedBytes > 0 else { return nil }
        return min(max(Double(decodedBytes) / Double(estimatedTotalBytes), 0.02), 0.99)
    }
}

struct LocalImportCandidate: Identifiable, Equatable, Sendable {
    enum DuplicateKind: Equatable, Sendable {
        case none
        case sameRJ
        case sameContent
    }

    let localUUID: UUID
    let stagedWorkDirectoryURL: URL
    let fallbackTitle: String
    let sourceInboxURLs: [URL]
    let scanSummary: LocalWorkMetadataResolver.DirectoryScanSummary
    var rjInput: String
    var matchedMetadata: LocalDLsiteMetadata?
    var isQuerying: Bool = false
    var queryFailedNotFound: Bool = false
    var willMergeIntoExisting: Bool = false
    var duplicateKind: DuplicateKind = .none

    var id: UUID { localUUID }
}

enum LocalAudioImportFailure: Error, Equatable, Sendable {
    case encrypted(sourceURL: URL, displayName: String, fromInbox: Bool, wrongPassword: Bool)
    case corrupt(String)
    case multivolume(String)
    case insufficientSpace(requiredText: String)
    case noPlayableAudio(String)
    case ioError(String)
}

private final class ActiveNativeArchiveJobBox: @unchecked Sendable {
    private let lock = NSLock()
    private var pointer: OpaquePointer?

    func attach(_ job: OpaquePointer) {
        lock.lock()
        pointer = job
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        if let pointer {
            neiro_archive_job_cancel(pointer)
        }
    }

    func detach(_ expected: OpaquePointer) {
        lock.lock()
        if pointer == expected {
            pointer = nil
        }
        lock.unlock()
    }
}

private final class LocalArchiveCallbackContext: @unchecked Sendable {
    var entries: [(relativePath: String, diskURL: URL, bytes: Int64)] = []
    var audioCount = 0
    var subtitleCount = 0
    var filteredCount = 0
    var unsupportedAudioCount = 0
    var lastProgressAt = ContinuousClock.now
    let onProgress: @Sendable (Int, Int, Int, Int64, String) -> Void

    init(onProgress: @escaping @Sendable (Int, Int, Int, Int64, String) -> Void) {
        self.onProgress = onProgress
    }

    func handleEntry(relativePath: String, diskPath: String, bytes: Int64) {
        let ext = LocalAudioSource.normalizedExtension(for: URL(fileURLWithPath: relativePath))
        if LocalAudioSource.isPlayableAudioExtension(ext) { audioCount += 1 }
        else if LocalAudioSource.isSubtitleExtension(ext) { subtitleCount += 1 }
        entries.append((relativePath: relativePath, diskURL: URL(fileURLWithPath: diskPath), bytes: bytes))
    }

    func handleDiagnostic(detail: String) {
        if detail == "__neiro_unsupported_audio__" {
            unsupportedAudioCount += 1
            filteredCount += 1
        } else if detail == "__neiro_junk__" {
            filteredCount += 1
        }
    }

    func handleProgress(decodedBytes: Int64, currentPath: String, force: Bool = false) {
        let now = ContinuousClock.now
        guard force || now - lastProgressAt >= .milliseconds(90) else { return }
        lastProgressAt = now
        onProgress(audioCount, subtitleCount, filteredCount, decodedBytes, currentPath)
    }
}

private let localArchiveEventHandler: NeiroArchiveEvent = { context, kind, path, detail, bytes, _, decoded in
    guard let context, let path, let detail else { return Int32(NEIRO_ARCHIVE_INVALID.rawValue) }
    return autoreleasepool {
        let callback = Unmanaged<LocalArchiveCallbackContext>.fromOpaque(context).takeUnretainedValue()
        let rel = String(cString: path)
        let detailStr = String(cString: detail)
        switch kind {
        case Int32(NEIRO_ARCHIVE_EVENT_ENTRY.rawValue):
            callback.handleEntry(relativePath: rel, diskPath: detailStr, bytes: Int64(bytes))
        case Int32(NEIRO_ARCHIVE_EVENT_DIAGNOSTIC.rawValue):
            callback.handleDiagnostic(detail: detailStr)
        case Int32(NEIRO_ARCHIVE_EVENT_PROGRESS.rawValue):
            callback.handleProgress(decodedBytes: Int64(decoded), currentPath: rel)
        default:
            break
        }
        return Int32(NEIRO_ARCHIVE_OK.rawValue)
    }
}

// MARK: - 导入协调器

/// 调度多来源本地音频导入：文件/目录拷贝与 `NeiroArchive` 流式解包、DLsite 补全、原子取消及暂存清理。
@Observable
@MainActor
final class LocalAudioImportCoordinator {
    static let shared = LocalAudioImportCoordinator()

    enum Stage: Equatable {
        case idle
        case extracting(LocalAudioImportProgress)
        case cancelled(fileName: String)
        case confirming([LocalImportCandidate])
        case blocked(LocalAudioImportFailure)
    }

    var stage: Stage = .idle
    var isPresented: Bool = false
    var fetchDLsiteEnabled: Bool = true
    var isCommitting: Bool = false
    /// 混合多选中被跳过（缺卷/损坏/无可播音轨）的简要原因列表，随确认页一并告知而不丢弃成功解包的完整作品。
    var skippedItemSummaries: [String] = []

    @ObservationIgnored private var activeTask: Task<Void, Never>?
    @ObservationIgnored private var activeSessionID = UUID()
    @ObservationIgnored private let activeJobBox = ActiveNativeArchiveJobBox()
    @ObservationIgnored private let fileManager = FileManager.default
    @ObservationIgnored private var ownedTempPickerURLs: [URL] = []
    @ObservationIgnored private var encryptedRetryDirectoryURL: URL?
    @ObservationIgnored private var encryptedRetryInboxURLs: [URL] = []
    @ObservationIgnored private var encryptedRetryDisplayName: String?
    private struct QueuedImportUnit {
        let unit: LocalImportWorkUnit
        let inboxURLsOverride: [URL]?
    }

    @ObservationIgnored private var preservedCandidatesBeforeEncrypted: [LocalImportCandidate] = []
    @ObservationIgnored private var preservedSkippedSummariesBeforeEncrypted: [String] = []
    @ObservationIgnored private var preservedFailedInboxURLs: Set<URL> = []
    @ObservationIgnored private var pendingRemainingUnitsAfterEncrypted: [QueuedImportUnit] = []
    @ObservationIgnored private var pendingBatchTotal: Int = 1
    @ObservationIgnored private var pendingQueueBaseIndex: Int = 0
    @ObservationIgnored private var pendingBatchFromInbox: Bool = false

    var isExtracting: Bool {
        if case .extracting = stage { return true }
        return false
    }

    func presentSheet() {
        isPresented = true
    }

    /// 处理外部 App 共享或「用 Neiro 打开」传入的文件 URL。
    func handleIncomingExternalURL(_ url: URL) {
        guard url.isFileURL else { return }
        presentSheet()
        importURLs([url], fromInbox: false)
    }

    func importInboxItems() {
        let items = LocalAudioLibraryStore.shared.pendingInboxItems()
        guard !items.isEmpty else { return }
        importURLs(items, fromInbox: true)
    }

    func importURLs(_ urls: [URL], fromInbox: Bool, ownsTemporaryCopies: Bool = false) {
        guard !urls.isEmpty else { return }
        activeSessionID = UUID()
        let sessionID = activeSessionID
        activeJobBox.cancel()
        activeTask?.cancel()
        cleanupPendingCandidates()
        clearEncryptedBatchContinuationState()
        cleanupEncryptedRetryDirectory()
        discardOwnedTempPickerCopies()
        skippedItemSummaries = []
        if ownsTemporaryCopies {
            ownedTempPickerURLs = urls
        }

        let shouldEnrich = fetchDLsiteEnabled && !APIClient.isPureOfflineMode
        activeTask = Task { [weak self] in
            await self?.runBatchImport(
                urls: urls,
                fromInbox: fromInbox,
                passphrase: nil,
                enrichOnline: shouldEnrich,
                sessionID: sessionID
            )
        }
    }

    func retryEncryptedArchive(sourceURL: URL, fromInbox: Bool, passphrase: String) {
        let trimmed = passphrase
        guard !trimmed.isEmpty else { return }
        activeSessionID = UUID()
        let sessionID = activeSessionID
        activeJobBox.cancel()
        activeTask?.cancel()
        let shouldEnrich = fetchDLsiteEnabled && !APIClient.isPureOfflineMode
        let preservedInbox = encryptedRetryInboxURLs
        let preservedDisplayName = encryptedRetryDisplayName
        activeTask = Task { [weak self] in
            await self?.runEncryptedRetry(
                stagedArchiveURL: sourceURL,
                displayName: preservedDisplayName ?? sourceURL.lastPathComponent,
                fromInbox: fromInbox,
                inboxURLs: preservedInbox,
                passphrase: trimmed,
                enrichOnline: shouldEnrich,
                sessionID: sessionID
            )
        }
    }

    func cancelActiveImport() {
        let currentName: String
        if case .extracting(let progress) = stage {
            currentName = progress.itemName
        } else {
            currentName = ""
        }
        activeSessionID = UUID()
        activeJobBox.cancel()
        activeTask?.cancel()
        activeTask = nil
        clearEncryptedBatchContinuationState()
        cleanupEncryptedRetryDirectory()
        skippedItemSummaries = []
        discardOwnedTempPickerCopies()
        if currentName.isEmpty {
            stage = .idle
        } else {
            stage = .cancelled(fileName: currentName)
        }
    }

    func dismissAndCleanup() {
        if isExtracting {
            cancelActiveImport()
        } else {
            activeSessionID = UUID()
        }
        cleanupPendingCandidates()
        clearEncryptedBatchContinuationState()
        cleanupEncryptedRetryDirectory()
        discardOwnedTempPickerCopies()
        skippedItemSummaries = []
        stage = .idle
        isPresented = false
    }

    func resetToIdle() {
        activeSessionID = UUID()
        cleanupPendingCandidates()
        clearEncryptedBatchContinuationState()
        cleanupEncryptedRetryDirectory()
        discardOwnedTempPickerCopies()
        skippedItemSummaries = []
        stage = .idle
    }

    /// 在确认页移除单条候选作品并立即回收其临时解压目录；若全部移除则自动回到初始待选态。
    func removeCandidate(id: UUID) {
        guard case .confirming(var candidates) = stage,
              let idx = candidates.firstIndex(where: { $0.id == id }) else {
            return
        }
        let removed = candidates.remove(at: idx)
        try? fileManager.removeItem(at: removed.stagedWorkDirectoryURL)
        if candidates.isEmpty {
            skippedItemSummaries = []
            cleanupEncryptedRetryDirectory()
            discardOwnedTempPickerCopies()
            stage = .idle
        } else {
            stage = .confirming(candidates)
        }
    }

    func rematchCandidate(id: UUID) async {
        guard case .confirming(var candidates) = stage,
              let idx = candidates.firstIndex(where: { $0.id == id }) else {
            return
        }
        let queryInput = candidates[idx].rjInput
        candidates[idx].isQuerying = true
        candidates[idx].queryFailedNotFound = false
        stage = .confirming(candidates)

        let meta = try? await LocalWorkMetadataResolver.fetchDLsiteMetadata(for: queryInput, forceRefresh: true)
        guard case .confirming(var latest) = stage,
              let latestIdx = latest.firstIndex(where: { $0.id == id }) else {
            return
        }
        latest[latestIdx].isQuerying = false
        if let meta {
            latest[latestIdx].rjInput = meta.rjCode
            latest[latestIdx].matchedMetadata = meta
            let existsRJ = LocalAudioLibraryStore.shared.existingRecord(forRJCode: meta.rjCode) != nil
            latest[latestIdx].willMergeIntoExisting = existsRJ
            latest[latestIdx].duplicateKind = existsRJ ? .sameRJ : .none
        } else {
            latest[latestIdx].queryFailedNotFound = true
        }
        stage = .confirming(latest)
    }

    func commitAllCandidates() async -> LocalWorkRecord? {
        guard case .confirming(let candidates) = stage, !candidates.isEmpty, !isCommitting else {
            return nil
        }
        isCommitting = true
        defer { isCommitting = false }

        var lastCommitted: LocalWorkRecord?
        var lastError: Error?
        var succeededInboxURLs: [URL] = []
        var failedInboxURLs = preservedFailedInboxURLs
        preservedFailedInboxURLs.removeAll()
        for item in candidates {
            do {
                var effectiveMeta = item.matchedMetadata
                if effectiveMeta == nil,
                   let rj = LocalWorkMetadataResolver.extractRJCode(from: item.rjInput) {
                    effectiveMeta = LocalDLsiteMetadata(
                        rjCode: rj,
                        title: nil,
                        circleName: nil,
                        voiceActors: [],
                        tagNames: [],
                        ageRating: nil,
                        releaseDate: nil,
                        price: nil,
                        officialPrice: nil,
                        isOnSale: nil,
                        discountRate: nil,
                        rating: nil,
                        rateCount: nil,
                        dlCount: nil,
                        remoteCoverURLString: nil,
                        downloadedCoverData: nil
                    )
                }
                let committed = try await LocalAudioLibraryStore.shared.commitPreparedImport(
                    localUUID: item.localUUID,
                    stagedWorkDirectoryURL: item.stagedWorkDirectoryURL,
                    fallbackTitle: item.fallbackTitle,
                    metadata: effectiveMeta,
                    mergeIntoExistingRJ: true
                )
                lastCommitted = committed
                succeededInboxURLs.append(contentsOf: item.sourceInboxURLs)
            } catch {
                lastError = error
                failedInboxURLs.formUnion(item.sourceInboxURLs)
                try? fileManager.removeItem(at: item.stagedWorkDirectoryURL)
            }
        }
        // 仅清理所有衍生作品全部入库成功的 Inbox 源路径，避免部分失败时误删整目录源包。
        var deletedInbox = Set<URL>()
        for inboxURL in succeededInboxURLs where !failedInboxURLs.contains(inboxURL) && deletedInbox.insert(inboxURL).inserted {
            try? fileManager.removeItem(at: inboxURL)
        }
        cleanupEncryptedRetryDirectory()
        clearEncryptedBatchContinuationState()
        discardOwnedTempPickerCopies()
        skippedItemSummaries = []
        if lastCommitted == nil, let lastError {
            stage = .blocked(.ioError(lastError.localizedDescription))
            return nil
        }
        stage = .idle
        isPresented = false
        return lastCommitted
    }

    // MARK: - 批量管线执行

    private func runEncryptedRetry(stagedArchiveURL: URL,
                                   displayName: String,
                                   fromInbox: Bool,
                                   inboxURLs: [URL],
                                   passphrase: String,
                                   enrichOnline: Bool,
                                   sessionID: UUID) async {
        let localUUID = UUID()
        let stagingWorkDir = makeStagingDirectory(name: "work-\(localUUID.uuidString)")
        let stagingFilesDir = stagingWorkDir.appendingPathComponent("Files", isDirectory: true)
        do {
            try fileManager.createDirectory(at: stagingFilesDir, withIntermediateDirectories: true)

            let availableSpace = await Task.detached(priority: .userInitiated) {
                Self.availableDiskBytes()
            }.value
            let estimatedSize = await Task.detached(priority: .userInitiated) {
                Self.estimatedSourceBytes(at: stagedArchiveURL, isDirectory: false)
            }.value

            guard activeSessionID == sessionID, !Task.isCancelled else {
                try? fileManager.removeItem(at: stagingWorkDir)
                return
            }

            let queueTotal = max(1, pendingBatchTotal)
            let queueIndex = min(queueTotal, max(1, pendingQueueBaseIndex))
            stage = .extracting(LocalAudioImportProgress(
                itemName: displayName,
                queueIndex: queueIndex,
                queueTotal: queueTotal,
                decodedBytes: 0,
                estimatedTotalBytes: estimatedSize,
                audioCount: 0,
                subtitleCount: 0,
                filteredCount: 0,
                currentMemberPath: displayName,
                availableFreeBytes: availableSpace
            ))

            let unsupportedCount = try await runNativeArchiveExtraction(
                readableArchiveURL: stagedArchiveURL,
                preserveDirectoryForRetry: stagedArchiveURL.deletingLastPathComponent(),
                displayName: displayName,
                fromInbox: fromInbox,
                inboxURLs: inboxURLs,
                passphrase: passphrase,
                stagingFilesDir: stagingFilesDir,
                estimatedSize: estimatedSize,
                index: queueIndex,
                total: queueTotal,
                availableSpace: availableSpace,
                sessionID: sessionID
            )

            let candidate = try await finalizeCandidate(
                localUUID: localUUID,
                stagingWorkDir: stagingWorkDir,
                stagingFilesDir: stagingFilesDir,
                displayName: displayName,
                sourceInboxURLs: fromInbox ? inboxURLs : [],
                enrichOnline: enrichOnline,
                extraUnsupportedAudioCount: unsupportedCount
            )
            guard activeSessionID == sessionID, !Task.isCancelled else {
                try? fileManager.removeItem(at: stagingWorkDir)
                return
            }
            cleanupEncryptedRetryDirectory()
            let preserved = preservedCandidatesBeforeEncrypted
            let preservedSkipped = preservedSkippedSummariesBeforeEncrypted
            let preservedFailedInbox = preservedFailedInboxURLs
            let remainingUnits = pendingRemainingUnitsAfterEncrypted
            let batchFromInbox = pendingBatchFromInbox
            preservedCandidatesBeforeEncrypted = []
            preservedSkippedSummariesBeforeEncrypted = []
            preservedFailedInboxURLs = []
            pendingRemainingUnitsAfterEncrypted = []
            pendingBatchTotal = 1
            pendingQueueBaseIndex = 0
            pendingBatchFromInbox = false

            await processUnitsLoop(
                units: remainingUnits,
                startIndex: queueIndex,
                total: queueTotal,
                initialPrepared: preserved + [candidate],
                initialSkipped: preservedSkipped,
                initialFailedInbox: preservedFailedInbox,
                fromInbox: batchFromInbox,
                passphrase: nil,
                enrichOnline: enrichOnline,
                sessionID: sessionID
            )
        } catch is CancellationError {
            try? fileManager.removeItem(at: stagingWorkDir)
            return
        } catch let failure as LocalAudioImportFailure {
            try? fileManager.removeItem(at: stagingWorkDir)
            guard activeSessionID == sessionID else { return }
            stage = .blocked(failure)
        } catch {
            try? fileManager.removeItem(at: stagingWorkDir)
            guard activeSessionID == sessionID else { return }
            stage = .blocked(.ioError(error.localizedDescription))
        }
    }

    private func runBatchImport(urls: [URL],
                                fromInbox: Bool,
                                passphrase: String?,
                                enrichOnline: Bool,
                                sessionID: UUID) async {
        let units = await Task.detached(priority: .userInitiated) {
            LocalAudioArchiveVolumePlanner.plan(urls: urls) { url in
                let granted = url.startAccessingSecurityScopedResource()
                defer { if granted { url.stopAccessingSecurityScopedResource() } }
                return (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            }
        }.value

        guard activeSessionID == sessionID, !Task.isCancelled else { return }
        let queued = units.map { QueuedImportUnit(unit: $0, inboxURLsOverride: nil) }
        await processUnitsLoop(
            units: queued,
            startIndex: 0,
            total: queued.count,
            initialPrepared: [],
            initialSkipped: [],
            initialFailedInbox: [],
            fromInbox: fromInbox,
            passphrase: passphrase,
            enrichOnline: enrichOnline,
            sessionID: sessionID
        )
    }

    private func processUnitsLoop(units: [QueuedImportUnit],
                                  startIndex: Int,
                                  total: Int,
                                  initialPrepared: [LocalImportCandidate],
                                  initialSkipped: [String],
                                  initialFailedInbox: Set<URL>,
                                  fromInbox: Bool,
                                  passphrase: String?,
                                  enrichOnline: Bool,
                                  sessionID: UUID) async {
        var queue = units
        var effectiveTotal = total
        var prepared = initialPrepared
        var skipped = initialSkipped
        var failedInbox = initialFailedInbox
        var lastFailure: LocalAudioImportFailure?
        var idx = 0
        while idx < queue.count {
            guard activeSessionID == sessionID, !Task.isCancelled else {
                cleanupCandidates(prepared)
                return
            }
            if case .directory(let dirURL, _) = queue[idx].unit,
               let nestedUnits = try? await expandDirectoryArchiveUnitsIfNeeded(at: dirURL) {
                let ownerOverride = queue[idx].inboxURLsOverride ?? (fromInbox ? [dirURL] : nil)
                let expanded = nestedUnits.map {
                    QueuedImportUnit(unit: $0, inboxURLsOverride: ownerOverride)
                }
                queue.replaceSubrange(idx...idx, with: expanded)
                effectiveTotal = max(effectiveTotal, startIndex + queue.count)
                continue
            }
            let item = queue[idx]
            let displayIndex = startIndex + idx + 1
            do {
                let produced = try await processWorkUnit(
                    item.unit,
                    index: displayIndex,
                    total: max(effectiveTotal, displayIndex),
                    fromInbox: fromInbox,
                    inboxURLsOverride: item.inboxURLsOverride,
                    passphrase: passphrase,
                    enrichOnline: enrichOnline,
                    sessionID: sessionID
                )
                prepared.append(contentsOf: produced)
            } catch is CancellationError {
                cleanupCandidates(prepared)
                return
            } catch let failure as LocalAudioImportFailure {
                if case .encrypted = failure {
                    preservedCandidatesBeforeEncrypted = prepared
                    preservedSkippedSummariesBeforeEncrypted = skipped
                    preservedFailedInboxURLs = failedInbox
                    pendingRemainingUnitsAfterEncrypted = Array(queue.dropFirst(idx + 1))
                    pendingBatchTotal = max(effectiveTotal, displayIndex)
                    pendingQueueBaseIndex = displayIndex
                    pendingBatchFromInbox = fromInbox
                    skippedItemSummaries = skipped
                    guard activeSessionID == sessionID else {
                        clearEncryptedBatchContinuationState()
                        return
                    }
                    stage = .blocked(failure)
                    return
                }
                if case .insufficientSpace = failure {
                    cleanupCandidates(prepared)
                    guard activeSessionID == sessionID else { return }
                    stage = .blocked(failure)
                    return
                }
                if max(effectiveTotal, 1) == 1 && prepared.isEmpty && idx == queue.count - 1 {
                    cleanupCandidates(prepared)
                    guard activeSessionID == sessionID else { return }
                    stage = .blocked(failure)
                    return
                }
                if fromInbox {
                    failedInbox.formUnion(item.inboxURLsOverride ?? naturalInboxURLs(for: item.unit))
                }
                lastFailure = failure
                skipped.append(Self.shortFailureSummary(for: failure))
            } catch {
                if max(effectiveTotal, 1) == 1 && prepared.isEmpty && idx == queue.count - 1 {
                    cleanupCandidates(prepared)
                    guard activeSessionID == sessionID else { return }
                    stage = .blocked(.ioError(error.localizedDescription))
                    return
                }
                if fromInbox {
                    failedInbox.formUnion(item.inboxURLsOverride ?? naturalInboxURLs(for: item.unit))
                }
                lastFailure = .ioError(error.localizedDescription)
                skipped.append(error.localizedDescription)
            }
            idx += 1
        }
        guard activeSessionID == sessionID, !Task.isCancelled else {
            cleanupCandidates(prepared)
            return
        }
        discardOwnedTempPickerCopies()
        if prepared.isEmpty {
            skippedItemSummaries = []
            preservedFailedInboxURLs.removeAll()
            stage = .blocked(lastFailure ?? .noPlayableAudio(""))
            return
        }
        preservedFailedInboxURLs = failedInbox
        skippedItemSummaries = skipped
        stage = .confirming(prepared)
    }

    private func naturalInboxURLs(for unit: LocalImportWorkUnit) -> [URL] {
        switch unit {
        case .directory(let url, _), .singleFile(let url, _):
            return [url]
        case .looseMediaBundle(let urls, _), .byteSplitArchive(let urls, _, _):
            return urls
        case .rarMultiVolume(let entries, _, _):
            return entries.map(\.sourceURL)
        case .splitZipArchive(let volumeURLs, let finalZipURL, _):
            return volumeURLs + [finalZipURL]
        case .missingVolume:
            return []
        }
    }

    private func expandDirectoryArchiveUnitsIfNeeded(at url: URL) async throws -> [LocalImportWorkUnit]? {
        let accessGranted = url.startAccessingSecurityScopedResource()
        defer { if accessGranted { url.stopAccessingSecurityScopedResource() } }
        try assertNotInternalStorage(url)

        return try await Task.detached(priority: .userInitiated) { () throws -> [LocalImportWorkUnit]? in
            let entries = try Self.enumerateDirectoryFiles(at: url)
            let hasAudio = entries.contains {
                LocalAudioSource.isPlayableAudioExtension(LocalAudioSource.normalizedExtension(for: $0.source))
            }
            guard !hasAudio else { return nil }
            let archiveURLs = entries.map(\.source).filter { fileURL in
                LocalAudioArchiveVolumePlanner.isRecognizedArchiveOrVolumeName(fileURL.lastPathComponent)
                    || Self.coordinatedSniffArchiveExtension(at: fileURL) != nil
            }
            guard !archiveURLs.isEmpty else { return nil }
            var groupedByFolder: [(folderKey: String, urls: [URL])] = []
            var folderIndexMap: [String: Int] = [:]
            for archiveURL in archiveURLs {
                let key = archiveURL.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath().path
                if let existingIdx = folderIndexMap[key] {
                    groupedByFolder[existingIdx].urls.append(archiveURL)
                } else {
                    folderIndexMap[key] = groupedByFolder.count
                    groupedByFolder.append((key, [archiveURL]))
                }
            }
            let nested = groupedByFolder.flatMap { group in
                LocalAudioArchiveVolumePlanner.plan(urls: group.urls) { _ in false }
            }
            return nested.isEmpty ? nil : nested
        }.value
    }

    private func processWorkUnit(_ unit: LocalImportWorkUnit,
                                 index: Int,
                                 total: Int,
                                 fromInbox: Bool,
                                 inboxURLsOverride: [URL]?,
                                 passphrase: String?,
                                 enrichOnline: Bool,
                                 sessionID: UUID) async throws -> [LocalImportCandidate] {
        switch unit {
        case .missingVolume(_, let missingName):
            throw LocalAudioImportFailure.multivolume(missingName)

        case .directory(let url, let displayName):
            return try await processDirectoryUnit(
                url: url,
                displayName: displayName,
                index: index,
                total: total,
                fromInbox: fromInbox,
                inboxURLsOverride: inboxURLsOverride,
                enrichOnline: enrichOnline,
                sessionID: sessionID
            )

        case .singleFile(let url, let displayName):
            let candidate = try await processSingleFileUnit(
                url: url,
                displayName: displayName,
                index: index,
                total: total,
                fromInbox: fromInbox,
                inboxURLsOverride: inboxURLsOverride,
                passphrase: passphrase,
                enrichOnline: enrichOnline,
                sessionID: sessionID
            )
            return [candidate]

        case .looseMediaBundle(let urls, let displayName):
            let candidate = try await processLooseMediaBundleUnit(
                urls: urls,
                displayName: displayName,
                index: index,
                total: total,
                fromInbox: fromInbox,
                inboxURLsOverride: inboxURLsOverride,
                enrichOnline: enrichOnline,
                sessionID: sessionID
            )
            return [candidate]

        case .byteSplitArchive(let urls, let displayName, let innerExtension):
            let candidate = try await processByteSplitArchiveUnit(
                urls: urls,
                displayName: displayName,
                innerExtension: innerExtension,
                index: index,
                total: total,
                fromInbox: fromInbox,
                inboxURLsOverride: inboxURLsOverride,
                passphrase: passphrase,
                enrichOnline: enrichOnline,
                sessionID: sessionID
            )
            return [candidate]

        case .rarMultiVolume(let entries, let firstVolumeFileName, let displayName):
            let candidate = try await processRarMultiVolumeUnit(
                entries: entries,
                firstVolumeFileName: firstVolumeFileName,
                displayName: displayName,
                index: index,
                total: total,
                fromInbox: fromInbox,
                inboxURLsOverride: inboxURLsOverride,
                passphrase: passphrase,
                enrichOnline: enrichOnline,
                sessionID: sessionID
            )
            return [candidate]

        case .splitZipArchive(let volumeURLs, let finalZipURL, let displayName):
            let candidate = try await processSplitZipArchiveUnit(
                volumeURLs: volumeURLs,
                finalZipURL: finalZipURL,
                displayName: displayName,
                index: index,
                total: total,
                fromInbox: fromInbox,
                inboxURLsOverride: inboxURLsOverride,
                passphrase: passphrase,
                enrichOnline: enrichOnline,
                sessionID: sessionID
            )
            return [candidate]
        }
    }

    private func assertNotInternalStorage(_ url: URL) throws {
        if let internalRoot = LocalAudioLibraryStore.shared.rootDirectoryURL ?? LocalAudioLibraryStore.defaultRootDirectory() {
            let candidatePath = url.standardizedFileURL.resolvingSymlinksInPath().path
            let internalPath = internalRoot.standardizedFileURL.resolvingSymlinksInPath().path
            if candidatePath == internalPath
                || candidatePath.hasPrefix(internalPath + "/")
                || internalPath.hasPrefix(candidatePath + "/") {
                throw LocalAudioImportFailure.ioError(NeiroLocalization.string("无法导入应用内部存储目录"))
            }
        }
    }

    private func processDirectoryUnit(url: URL,
                                      displayName: String,
                                      index: Int,
                                      total: Int,
                                      fromInbox: Bool,
                                      inboxURLsOverride: [URL]?,
                                      enrichOnline: Bool,
                                      sessionID: UUID) async throws -> [LocalImportCandidate] {
        let accessGranted = url.startAccessingSecurityScopedResource()
        defer { if accessGranted { url.stopAccessingSecurityScopedResource() } }
        try assertNotInternalStorage(url)

        let dirProbe = try await Task.detached(priority: .userInitiated) {
            let entries = try Self.enumerateDirectoryFiles(at: url)
            let free = Self.availableDiskBytes()
            let totalBytes = entries.reduce(Int64(0)) { $0 + $1.bytes }
            let hasAudio = entries.contains {
                LocalAudioSource.isPlayableAudioExtension(LocalAudioSource.normalizedExtension(for: $0.source))
            }
            return (entries, free, totalBytes, hasAudio)
        }.value

        let entries = dirProbe.0
        let availableSpace = dirProbe.1
        let estimatedSize = dirProbe.2
        let hasDirectAudio = dirProbe.3

        guard hasDirectAudio else {
            throw LocalAudioImportFailure.noPlayableAudio(displayName)
        }

        let minimumNeeded = max(estimatedSize, 64 * 1024 * 1024) + 256 * 1024 * 1024
        if availableSpace > 0 && availableSpace < minimumNeeded {
            throw LocalAudioImportFailure.insufficientSpace(requiredText: ByteFormatter.humanReadable(minimumNeeded))
        }

        let localUUID = UUID()
        let stagingWorkDir = makeStagingDirectory(name: "work-\(localUUID.uuidString)")
        let stagingFilesDir = stagingWorkDir.appendingPathComponent("Files", isDirectory: true)
        try fileManager.createDirectory(at: stagingFilesDir, withIntermediateDirectories: true)

        if activeSessionID == sessionID {
            stage = .extracting(LocalAudioImportProgress(
                itemName: displayName,
                queueIndex: index,
                queueTotal: total,
                decodedBytes: 0,
                estimatedTotalBytes: estimatedSize,
                audioCount: 0,
                subtitleCount: 0,
                filteredCount: 0,
                currentMemberPath: displayName,
                availableFreeBytes: availableSpace
            ))
        }

        do {
            let unsupportedCount = try await copyEnumeratedDirectoryEntries(
                entries,
                into: stagingFilesDir,
                itemName: displayName,
                index: index,
                total: total,
                estimatedSize: estimatedSize,
                availableSpace: availableSpace,
                sessionID: sessionID
            )
            let candidate = try await finalizeCandidate(
                localUUID: localUUID,
                stagingWorkDir: stagingWorkDir,
                stagingFilesDir: stagingFilesDir,
                displayName: displayName,
                sourceInboxURLs: inboxURLsOverride ?? (fromInbox ? [url] : []),
                enrichOnline: enrichOnline,
                extraUnsupportedAudioCount: unsupportedCount
            )
            return [candidate]
        } catch {
            try? fileManager.removeItem(at: stagingWorkDir)
            throw error
        }
    }

    private func processSingleFileUnit(url: URL,
                                       displayName: String,
                                       index: Int,
                                       total: Int,
                                       fromInbox: Bool,
                                       inboxURLsOverride: [URL]?,
                                       passphrase: String?,
                                       enrichOnline: Bool,
                                       sessionID: UUID) async throws -> LocalImportCandidate {
        let localUUID = UUID()
        let stagingWorkDir = makeStagingDirectory(name: "work-\(localUUID.uuidString)")
        let stagingFilesDir = stagingWorkDir.appendingPathComponent("Files", isDirectory: true)
        try fileManager.createDirectory(at: stagingFilesDir, withIntermediateDirectories: true)

        let accessGranted = url.startAccessingSecurityScopedResource()
        defer { if accessGranted { url.stopAccessingSecurityScopedResource() } }

        do {
            try assertNotInternalStorage(url)
            let probe = await Task.detached(priority: .userInitiated) { () -> (ext: String, sniffedArchiveExt: String?, freeSpace: Int64, estimatedSize: Int64) in
                let canonicalName = LocalAudioArchiveVolumePlanner.sanitizeAntiCensorshipArchiveName(url.lastPathComponent)
                let ext = URL(fileURLWithPath: canonicalName).pathExtension.lowercased()
                let free = Self.availableDiskBytes()
                let est = Self.estimatedSourceBytes(at: url, isDirectory: false)
                var sniffed: String?
                if !LocalAudioSource.isArchiveExtension(ext) && !LocalAudioSource.isPlayableAudioExtension(ext) {
                    sniffed = Self.coordinatedSniffArchiveExtension(at: url)
                }
                return (ext, sniffed, free, est)
            }.value

            let availableSpace = probe.freeSpace
            let estimatedSize = probe.estimatedSize
            let minimumNeeded = max(estimatedSize, 64 * 1024 * 1024) + 256 * 1024 * 1024
            if availableSpace > 0 && availableSpace < minimumNeeded {
                throw LocalAudioImportFailure.insufficientSpace(requiredText: ByteFormatter.humanReadable(minimumNeeded))
            }

            if activeSessionID == sessionID {
                stage = .extracting(LocalAudioImportProgress(
                    itemName: displayName,
                    queueIndex: index,
                    queueTotal: total,
                    decodedBytes: 0,
                    estimatedTotalBytes: estimatedSize,
                    audioCount: 0,
                    subtitleCount: 0,
                    filteredCount: 0,
                    currentMemberPath: displayName,
                    availableFreeBytes: availableSpace
                ))
            }

            var unsupportedCount = 0
            if LocalAudioSource.isArchiveExtension(probe.ext) || probe.sniffedArchiveExt != nil {
                let effectiveExt = probe.sniffedArchiveExt ?? probe.ext
                let tempArchiveDir = makeStagingDirectory(name: "extract-work-\(UUID().uuidString)")
                defer { try? fileManager.removeItem(at: tempArchiveDir) }
                let readableArchiveURL = try await Self.resolveReadableArchiveFileURL(
                    from: url,
                    preferredExtension: effectiveExt,
                    tempDirectory: tempArchiveDir
                )
                unsupportedCount = try await runNativeArchiveExtraction(
                    readableArchiveURL: readableArchiveURL,
                    preserveDirectoryForRetry: nil,
                    displayName: displayName,
                    fromInbox: fromInbox,
                    inboxURLs: inboxURLsOverride ?? (fromInbox ? [url] : []),
                    passphrase: passphrase,
                    stagingFilesDir: stagingFilesDir,
                    estimatedSize: estimatedSize,
                    index: index,
                    total: total,
                    availableSpace: availableSpace,
                    sessionID: sessionID
                )
            } else if LocalAudioSource.isPlayableAudioExtension(probe.ext) {
                let safeName = url.lastPathComponent.replacingOccurrences(of: ":", with: "_")
                let target = stagingFilesDir.appendingPathComponent(safeName, isDirectory: false)
                try await Self.coordinatedCopy(from: url, to: target)
            } else {
                throw LocalAudioImportFailure.noPlayableAudio(displayName)
            }

            return try await finalizeCandidate(
                localUUID: localUUID,
                stagingWorkDir: stagingWorkDir,
                stagingFilesDir: stagingFilesDir,
                displayName: displayName,
                sourceInboxURLs: inboxURLsOverride ?? (fromInbox ? [url] : []),
                enrichOnline: enrichOnline,
                extraUnsupportedAudioCount: unsupportedCount
            )
        } catch {
            try? fileManager.removeItem(at: stagingWorkDir)
            throw error
        }
    }

    private func processByteSplitArchiveUnit(urls: [URL],
                                             displayName: String,
                                             innerExtension: String,
                                             index: Int,
                                             total: Int,
                                             fromInbox: Bool,
                                             inboxURLsOverride: [URL]?,
                                             passphrase: String?,
                                             enrichOnline: Bool,
                                             sessionID: UUID) async throws -> LocalImportCandidate {
        let localUUID = UUID()
        let stagingWorkDir = makeStagingDirectory(name: "work-\(localUUID.uuidString)")
        let stagingFilesDir = stagingWorkDir.appendingPathComponent("Files", isDirectory: true)
        try fileManager.createDirectory(at: stagingFilesDir, withIntermediateDirectories: true)

        let grantedURLs = urls.filter { $0.startAccessingSecurityScopedResource() }
        defer { grantedURLs.forEach { $0.stopAccessingSecurityScopedResource() } }

        do {
            for u in urls { try assertNotInternalStorage(u) }
            let probe = await Task.detached(priority: .userInitiated) { () -> (freeSpace: Int64, estimatedSize: Int64) in
                let free = Self.availableDiskBytes()
                let totalBytes = urls.reduce(Int64(0)) { $0 + Self.estimatedSourceBytes(at: $1, isDirectory: false) }
                return (free, totalBytes)
            }.value

            let availableSpace = probe.freeSpace
            let estimatedSize = probe.estimatedSize
            let minimumNeeded = max(estimatedSize * 2, 128 * 1024 * 1024) + 256 * 1024 * 1024
            if availableSpace > 0 && availableSpace < minimumNeeded {
                throw LocalAudioImportFailure.insufficientSpace(requiredText: ByteFormatter.humanReadable(minimumNeeded))
            }

            let mergingLabel = NeiroLocalization.string("正在合并分卷")
            if activeSessionID == sessionID {
                stage = .extracting(LocalAudioImportProgress(
                    itemName: displayName,
                    queueIndex: index,
                    queueTotal: total,
                    decodedBytes: 0,
                    estimatedTotalBytes: estimatedSize,
                    audioCount: 0,
                    subtitleCount: 0,
                    filteredCount: 0,
                    currentMemberPath: mergingLabel,
                    availableFreeBytes: availableSpace
                ))
            }

            let tempArchiveDir = makeStagingDirectory(name: "extract-split-\(UUID().uuidString)")
            defer { try? fileManager.removeItem(at: tempArchiveDir) }
            let combinedURL = tempArchiveDir.appendingPathComponent("combined.\(innerExtension)", isDirectory: false)

            try await Self.concatenateByteSplitVolumes(urls: urls, into: combinedURL) { [weak self] written in
                Task { @MainActor [weak self] in
                    guard let self, self.activeSessionID == sessionID, case .extracting = self.stage else { return }
                    self.stage = .extracting(LocalAudioImportProgress(
                        itemName: displayName,
                        queueIndex: index,
                        queueTotal: total,
                        decodedBytes: written,
                        estimatedTotalBytes: max(estimatedSize, written),
                        audioCount: 0,
                        subtitleCount: 0,
                        filteredCount: 0,
                        currentMemberPath: mergingLabel,
                        availableFreeBytes: availableSpace
                    ))
                }
            }

            let unsupportedCount = try await runNativeArchiveExtraction(
                readableArchiveURL: combinedURL,
                preserveDirectoryForRetry: nil,
                displayName: displayName,
                fromInbox: fromInbox,
                inboxURLs: inboxURLsOverride ?? (fromInbox ? urls : []),
                passphrase: passphrase,
                stagingFilesDir: stagingFilesDir,
                estimatedSize: estimatedSize,
                index: index,
                total: total,
                availableSpace: availableSpace,
                sessionID: sessionID
            )

            return try await finalizeCandidate(
                localUUID: localUUID,
                stagingWorkDir: stagingWorkDir,
                stagingFilesDir: stagingFilesDir,
                displayName: displayName,
                sourceInboxURLs: inboxURLsOverride ?? (fromInbox ? urls : []),
                enrichOnline: enrichOnline,
                extraUnsupportedAudioCount: unsupportedCount
            )
        } catch {
            try? fileManager.removeItem(at: stagingWorkDir)
            throw error
        }
    }

    private func processRarMultiVolumeUnit(entries: [LocalImportWorkUnit.StagedVolumeEntry],
                                           firstVolumeFileName: String,
                                           displayName: String,
                                           index: Int,
                                           total: Int,
                                           fromInbox: Bool,
                                           inboxURLsOverride: [URL]?,
                                           passphrase: String?,
                                           enrichOnline: Bool,
                                           sessionID: UUID) async throws -> LocalImportCandidate {
        let localUUID = UUID()
        let stagingWorkDir = makeStagingDirectory(name: "work-\(localUUID.uuidString)")
        let stagingFilesDir = stagingWorkDir.appendingPathComponent("Files", isDirectory: true)
        try fileManager.createDirectory(at: stagingFilesDir, withIntermediateDirectories: true)

        let sourceURLs = entries.map(\.sourceURL)
        let grantedURLs = sourceURLs.filter { $0.startAccessingSecurityScopedResource() }
        defer { grantedURLs.forEach { $0.stopAccessingSecurityScopedResource() } }

        do {
            for u in sourceURLs { try assertNotInternalStorage(u) }
            let probe = await Task.detached(priority: .userInitiated) { () -> (freeSpace: Int64, estimatedSize: Int64) in
                let free = Self.availableDiskBytes()
                let totalBytes = sourceURLs.reduce(Int64(0)) { $0 + Self.estimatedSourceBytes(at: $1, isDirectory: false) }
                return (free, totalBytes)
            }.value

            let availableSpace = probe.freeSpace
            let estimatedSize = probe.estimatedSize
            let minimumNeeded = max(estimatedSize * 2, 128 * 1024 * 1024) + 256 * 1024 * 1024
            if availableSpace > 0 && availableSpace < minimumNeeded {
                throw LocalAudioImportFailure.insufficientSpace(requiredText: ByteFormatter.humanReadable(minimumNeeded))
            }

            let tempArchiveDir = makeStagingDirectory(name: "extract-rarvol-\(UUID().uuidString)")
            let volumesDir = tempArchiveDir.appendingPathComponent("Volumes", isDirectory: true)
            try fileManager.createDirectory(at: volumesDir, withIntermediateDirectories: true)
            defer { try? fileManager.removeItem(at: tempArchiveDir) }

            let mergingLabel = NeiroLocalization.string("正在合并分卷")
            if activeSessionID == sessionID {
                stage = .extracting(LocalAudioImportProgress(
                    itemName: displayName,
                    queueIndex: index,
                    queueTotal: total,
                    decodedBytes: 0,
                    estimatedTotalBytes: estimatedSize,
                    audioCount: 0,
                    subtitleCount: 0,
                    filteredCount: 0,
                    currentMemberPath: mergingLabel,
                    availableFreeBytes: availableSpace
                ))
            }

            for entry in entries {
                try Task.checkCancellation()
                let dest = volumesDir.appendingPathComponent(entry.canonicalFileName, isDirectory: false)
                try await Self.coordinatedCopy(from: entry.sourceURL, to: dest)
            }

            let canonicalFirstURL = volumesDir
                .appendingPathComponent(firstVolumeFileName, isDirectory: false)
                .standardizedFileURL
                .resolvingSymlinksInPath()

            let unsupportedCount = try await runNativeArchiveExtraction(
                readableArchiveURL: canonicalFirstURL,
                preserveDirectoryForRetry: volumesDir,
                displayName: displayName,
                fromInbox: fromInbox,
                inboxURLs: inboxURLsOverride ?? (fromInbox ? sourceURLs : []),
                passphrase: passphrase,
                stagingFilesDir: stagingFilesDir,
                estimatedSize: estimatedSize,
                index: index,
                total: total,
                availableSpace: availableSpace,
                sessionID: sessionID
            )

            return try await finalizeCandidate(
                localUUID: localUUID,
                stagingWorkDir: stagingWorkDir,
                stagingFilesDir: stagingFilesDir,
                displayName: displayName,
                sourceInboxURLs: inboxURLsOverride ?? (fromInbox ? sourceURLs : []),
                enrichOnline: enrichOnline,
                extraUnsupportedAudioCount: unsupportedCount
            )
        } catch {
            try? fileManager.removeItem(at: stagingWorkDir)
            throw error
        }
    }

    private func processSplitZipArchiveUnit(volumeURLs: [URL],
                                            finalZipURL: URL,
                                            displayName: String,
                                            index: Int,
                                            total: Int,
                                            fromInbox: Bool,
                                            inboxURLsOverride: [URL]?,
                                            passphrase: String?,
                                            enrichOnline: Bool,
                                            sessionID: UUID) async throws -> LocalImportCandidate {
        let localUUID = UUID()
        let stagingWorkDir = makeStagingDirectory(name: "work-\(localUUID.uuidString)")
        let stagingFilesDir = stagingWorkDir.appendingPathComponent("Files", isDirectory: true)
        try fileManager.createDirectory(at: stagingFilesDir, withIntermediateDirectories: true)

        let allURLs = volumeURLs + [finalZipURL]
        let grantedURLs = allURLs.filter { $0.startAccessingSecurityScopedResource() }
        defer { grantedURLs.forEach { $0.stopAccessingSecurityScopedResource() } }

        do {
            for u in allURLs { try assertNotInternalStorage(u) }
            let probe = await Task.detached(priority: .userInitiated) { () -> (freeSpace: Int64, estimatedSize: Int64) in
                let free = Self.availableDiskBytes()
                let totalBytes = allURLs.reduce(Int64(0)) { $0 + Self.estimatedSourceBytes(at: $1, isDirectory: false) }
                return (free, totalBytes)
            }.value

            let availableSpace = probe.freeSpace
            let estimatedSize = probe.estimatedSize
            let minimumNeeded = max(estimatedSize * 2, 128 * 1024 * 1024) + 256 * 1024 * 1024
            if availableSpace > 0 && availableSpace < minimumNeeded {
                throw LocalAudioImportFailure.insufficientSpace(requiredText: ByteFormatter.humanReadable(minimumNeeded))
            }

            let mergingLabel = NeiroLocalization.string("正在合并分卷")
            if activeSessionID == sessionID {
                stage = .extracting(LocalAudioImportProgress(
                    itemName: displayName,
                    queueIndex: index,
                    queueTotal: total,
                    decodedBytes: 0,
                    estimatedTotalBytes: estimatedSize,
                    audioCount: 0,
                    subtitleCount: 0,
                    filteredCount: 0,
                    currentMemberPath: mergingLabel,
                    availableFreeBytes: availableSpace
                ))
            }

            let tempArchiveDir = makeStagingDirectory(name: "extract-splitzip-\(UUID().uuidString)")
            let partsDir = tempArchiveDir.appendingPathComponent("Parts", isDirectory: true)
            try fileManager.createDirectory(at: partsDir, withIntermediateDirectories: true)
            defer { try? fileManager.removeItem(at: tempArchiveDir) }

            var localPartURLs: [URL] = []
            for (idx, partURL) in volumeURLs.enumerated() {
                try Task.checkCancellation()
                let dest = partsDir.appendingPathComponent(String(format: "part-%03d.z", idx + 1), isDirectory: false)
                try await Self.coordinatedCopy(from: partURL, to: dest)
                localPartURLs.append(dest)
            }
            let localFinalZipURL = partsDir.appendingPathComponent("final.zip", isDirectory: false)
            try await Self.coordinatedCopy(from: finalZipURL, to: localFinalZipURL)

            let mergedZipURL = tempArchiveDir.appendingPathComponent("merged.zip", isDirectory: false)
            let immutableParts = localPartURLs
            let reportMergeProgress: @Sendable (Int64) -> Void = { [weak self] written in
                Task { @MainActor [weak self] in
                    guard let self, self.activeSessionID == sessionID, case .extracting = self.stage else { return }
                    self.stage = .extracting(LocalAudioImportProgress(
                        itemName: displayName,
                        queueIndex: index,
                        queueTotal: total,
                        decodedBytes: written,
                        estimatedTotalBytes: max(estimatedSize, written),
                        audioCount: 0,
                        subtitleCount: 0,
                        filteredCount: 0,
                        currentMemberPath: mergingLabel,
                        availableFreeBytes: availableSpace
                    ))
                }
            }
            do {
                try await Task.detached(priority: .userInitiated) {
                    try SplitZipMerger.merge(
                        orderedParts: immutableParts,
                        finalZipURL: localFinalZipURL,
                        destinationURL: mergedZipURL,
                        onProgress: reportMergeProgress
                    )
                }.value
            } catch let mergeError as SplitZipMerger.MergeError {
                switch mergeError {
                case .unsupportedDiskReference:
                    throw LocalAudioImportFailure.multivolume("")
                case .invalidEndRecord:
                    throw LocalAudioImportFailure.corrupt(displayName)
                case .emptyInput, .ioFailed:
                    throw LocalAudioImportFailure.ioError(NeiroLocalization.string("无法创建分卷合并文件"))
                }
            }
            try? fileManager.removeItem(at: partsDir)

            let unsupportedCount = try await runNativeArchiveExtraction(
                readableArchiveURL: mergedZipURL,
                preserveDirectoryForRetry: nil,
                displayName: displayName,
                fromInbox: fromInbox,
                inboxURLs: inboxURLsOverride ?? (fromInbox ? allURLs : []),
                passphrase: passphrase,
                stagingFilesDir: stagingFilesDir,
                estimatedSize: estimatedSize,
                index: index,
                total: total,
                availableSpace: availableSpace,
                sessionID: sessionID
            )

            return try await finalizeCandidate(
                localUUID: localUUID,
                stagingWorkDir: stagingWorkDir,
                stagingFilesDir: stagingFilesDir,
                displayName: displayName,
                sourceInboxURLs: inboxURLsOverride ?? (fromInbox ? allURLs : []),
                enrichOnline: enrichOnline,
                extraUnsupportedAudioCount: unsupportedCount
            )
        } catch {
            try? fileManager.removeItem(at: stagingWorkDir)
            throw error
        }
    }

    private func finalizeCandidate(localUUID: UUID,
                                   stagingWorkDir: URL,
                                   stagingFilesDir: URL,
                                   displayName: String,
                                   sourceInboxURLs: [URL],
                                   enrichOnline: Bool,
                                   extraUnsupportedAudioCount: Int = 0) async throws -> LocalImportCandidate {
        try Task.checkCancellation()
        let rawScan = await LocalWorkMetadataResolver.scanDirectory(
            workDirectoryURL: stagingWorkDir,
            filesDirectoryURL: stagingFilesDir,
            fallbackTitle: displayName
        )
        let scan = extraUnsupportedAudioCount > 0
            ? LocalWorkMetadataResolver.DirectoryScanSummary(
                tree: rawScan.tree,
                audioTrackCount: rawScan.audioTrackCount,
                subtitleCount: rawScan.subtitleCount,
                skippedUnsupportedAudioCount: rawScan.skippedUnsupportedAudioCount + extraUnsupportedAudioCount,
                totalBytes: rawScan.totalBytes,
                totalDurationSeconds: rawScan.totalDurationSeconds,
                bestLocalCoverRelativePath: rawScan.bestLocalCoverRelativePath,
                peeledFolderNames: rawScan.peeledFolderNames,
                fallbackTitle: rawScan.fallbackTitle
            )
            : rawScan
        guard scan.audioTrackCount > 0 else {
            try? fileManager.removeItem(at: stagingWorkDir)
            throw LocalAudioImportFailure.noPlayableAudio(displayName)
        }

        let peeledHints = scan.peeledFolderNames
        let sniffedRJ = await Task.detached(priority: .userInitiated) {
            LocalWorkMetadataResolver.sniffRJCode(
                archiveOrFolderName: displayName,
                filesDirectoryURL: stagingFilesDir,
                additionalHints: peeledHints
            )
        }.value
        var metadata: LocalDLsiteMetadata?
        if let sniffedRJ, enrichOnline {
            metadata = try? await LocalWorkMetadataResolver.fetchDLsiteMetadata(for: sniffedRJ)
        }
        let effectiveRJ = metadata?.rjCode ?? sniffedRJ
        let willMerge = effectiveRJ.flatMap { LocalAudioLibraryStore.shared.existingRecord(forRJCode: $0) } != nil
        let duplicateKind: LocalImportCandidate.DuplicateKind
        if willMerge {
            duplicateKind = .sameRJ
        } else if effectiveRJ == nil,
                  LocalAudioLibraryStore.shared.existingDuplicateRecord(
                    fallbackTitle: scan.fallbackTitle,
                    audioTrackCount: scan.audioTrackCount,
                    totalBytes: scan.totalBytes
                  ) != nil {
            duplicateKind = .sameContent
        } else {
            duplicateKind = .none
        }

        return LocalImportCandidate(
            localUUID: localUUID,
            stagedWorkDirectoryURL: stagingWorkDir,
            fallbackTitle: scan.fallbackTitle,
            sourceInboxURLs: sourceInboxURLs,
            scanSummary: scan,
            rjInput: effectiveRJ ?? "",
            matchedMetadata: metadata,
            isQuerying: false,
            queryFailedNotFound: false,
            willMergeIntoExisting: willMerge,
            duplicateKind: duplicateKind
        )
    }

    private func processLooseMediaBundleUnit(urls: [URL],
                                             displayName: String,
                                             index: Int,
                                             total: Int,
                                             fromInbox: Bool,
                                             inboxURLsOverride: [URL]?,
                                             enrichOnline: Bool,
                                             sessionID: UUID) async throws -> LocalImportCandidate {
        let localUUID = UUID()
        let stagingWorkDir = makeStagingDirectory(name: "work-\(localUUID.uuidString)")
        let stagingFilesDir = stagingWorkDir.appendingPathComponent("Files", isDirectory: true)
        try fileManager.createDirectory(at: stagingFilesDir, withIntermediateDirectories: true)

        let grantedURLs = urls.filter { $0.startAccessingSecurityScopedResource() }
        defer { grantedURLs.forEach { $0.stopAccessingSecurityScopedResource() } }

        do {
            for u in urls { try assertNotInternalStorage(u) }
            let probe = await Task.detached(priority: .userInitiated) { () -> (freeSpace: Int64, estimatedSize: Int64, entries: [(source: URL, relative: String, bytes: Int64)]) in
                let free = Self.availableDiskBytes()
                var usedNames = Set<String>()
                var entries: [(source: URL, relative: String, bytes: Int64)] = []
                var totalBytes: Int64 = 0
                for fileURL in urls {
                    let size = Self.estimatedSourceBytes(at: fileURL, isDirectory: false)
                    totalBytes += size
                    let rawName = fileURL.lastPathComponent
                    let ext = fileURL.pathExtension
                    let stem = ext.isEmpty ? rawName : URL(fileURLWithPath: rawName).deletingPathExtension().lastPathComponent
                    var candidateName = rawName
                    var suffix = 2
                    while !usedNames.insert(candidateName.lowercased()).inserted {
                        candidateName = ext.isEmpty ? "\(stem) (\(suffix))" : "\(stem) (\(suffix)).\(ext)"
                        suffix += 1
                    }
                    entries.append((fileURL, candidateName, size))
                }
                return (free, totalBytes, entries)
            }.value
            let availableSpace = probe.freeSpace
            let estimatedSize = probe.estimatedSize
            let minimumNeeded = max(estimatedSize, 64 * 1024 * 1024) + 256 * 1024 * 1024
            if availableSpace > 0 && availableSpace < minimumNeeded {
                throw LocalAudioImportFailure.insufficientSpace(requiredText: ByteFormatter.humanReadable(minimumNeeded))
            }

            if activeSessionID == sessionID {
                stage = .extracting(LocalAudioImportProgress(
                    itemName: displayName,
                    queueIndex: index,
                    queueTotal: total,
                    decodedBytes: 0,
                    estimatedTotalBytes: estimatedSize,
                    audioCount: 0,
                    subtitleCount: 0,
                    filteredCount: 0,
                    currentMemberPath: displayName,
                    availableFreeBytes: availableSpace
                ))
            }

            let unsupportedCount = try await copyEnumeratedDirectoryEntries(
                probe.entries,
                into: stagingFilesDir,
                itemName: displayName,
                index: index,
                total: total,
                estimatedSize: estimatedSize,
                availableSpace: availableSpace,
                sessionID: sessionID
            )
            return try await finalizeCandidate(
                localUUID: localUUID,
                stagingWorkDir: stagingWorkDir,
                stagingFilesDir: stagingFilesDir,
                displayName: displayName,
                sourceInboxURLs: inboxURLsOverride ?? (fromInbox ? urls : []),
                enrichOnline: enrichOnline,
                extraUnsupportedAudioCount: unsupportedCount
            )
        } catch {
            try? fileManager.removeItem(at: stagingWorkDir)
            throw error
        }
    }

    private func clearEncryptedBatchContinuationState() {
        if !preservedCandidatesBeforeEncrypted.isEmpty {
            cleanupCandidates(preservedCandidatesBeforeEncrypted)
            preservedCandidatesBeforeEncrypted = []
        }
        preservedSkippedSummariesBeforeEncrypted = []
        preservedFailedInboxURLs = []
        pendingRemainingUnitsAfterEncrypted = []
        pendingBatchTotal = 1
        pendingQueueBaseIndex = 0
        pendingBatchFromInbox = false
    }

    private static func shortFailureSummary(for failure: LocalAudioImportFailure) -> String {
        switch failure {
        case .multivolume(let missing):
            return missing.isEmpty
                ? NeiroLocalization.string("缺少分卷文件")
                : String(format: NeiroLocalization.string("请补选完整分卷（缺少 %@）"), missing)
        case .corrupt(let name):
            return name.isEmpty
                ? NeiroLocalization.string("压缩包已损坏")
                : "\(name)：\(NeiroLocalization.string("压缩包已损坏"))"
        case .noPlayableAudio(let name):
            return name.isEmpty
                ? NeiroLocalization.string("未找到可播音轨")
                : "\(name)：\(NeiroLocalization.string("未找到可播音轨"))"
        case .ioError(let msg):
            return msg
        case .encrypted(_, let name, _, _):
            return "\(name)：\(NeiroLocalization.string("需要解压密码"))"
        case .insufficientSpace(let req):
            return String(format: NeiroLocalization.string("至少需要 %@ 可用空间"), req)
        }
    }

    /// 应用冷启动时清扫上次崩溃、强杀或异常退出遗留的暂存解压目录与陈旧文件选择器临时副本，防止静默占用系统空间。
    static func purgeStaleTemporaryImportFiles() {
        let coordinator = shared
        guard !coordinator.isExtracting, case .idle = coordinator.stage else { return }
        let stagingRoot = coordinator.stagingRootURL()
        let tempRoot = FileManager.default.temporaryDirectory
        Task.detached(priority: .utility) {
            let fm = FileManager.default
            if fm.fileExists(atPath: stagingRoot.path) {
                try? fm.removeItem(at: stagingRoot)
            }
            guard let tmpItems = try? fm.contentsOfDirectory(
                at: tempRoot,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: []
            ) else { return }
            let cutoff = Date().addingTimeInterval(-600)
            for dir in tmpItems where dir.lastPathComponent.hasSuffix("-Inbox") {
                guard (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                      let files = try? fm.contentsOfDirectory(
                        at: dir,
                        includingPropertiesForKeys: [.contentModificationDateKey],
                        options: []
                      ) else { continue }
                for file in files {
                    let modDate = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                    if modDate == nil || modDate! < cutoff {
                        try? fm.removeItem(at: file)
                    }
                }
            }
        }
    }

    private func runNativeArchiveExtraction(readableArchiveURL: URL,
                                            preserveDirectoryForRetry: URL?,
                                            displayName: String,
                                            fromInbox: Bool,
                                            inboxURLs: [URL],
                                            passphrase: String?,
                                            stagingFilesDir: URL,
                                            estimatedSize: Int64,
                                            index: Int,
                                            total: Int,
                                            availableSpace: Int64,
                                            sessionID: UUID) async throws -> Int {
        let rawTempDir = makeStagingDirectory(name: "extract-raw-\(UUID().uuidString)")
        let rawStagingDir = rawTempDir.appendingPathComponent("Raw", isDirectory: true)
        try fileManager.createDirectory(at: rawStagingDir, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: rawTempDir) }

        let jobBox = activeJobBox
        let reportProgress: @Sendable (Int, Int, Int, Int64, String) -> Void = { [weak self] audio, sub, filtered, decoded, path in
            Task { @MainActor [weak self] in
                guard let self, self.activeSessionID == sessionID else { return }
                if case .extracting = self.stage {
                    self.stage = .extracting(LocalAudioImportProgress(
                        itemName: displayName,
                        queueIndex: index,
                        queueTotal: total,
                        decodedBytes: decoded,
                        estimatedTotalBytes: max(estimatedSize, decoded),
                        audioCount: audio,
                        subtitleCount: sub,
                        filteredCount: filtered,
                        currentMemberPath: path,
                        availableFreeBytes: availableSpace
                    ))
                }
            }
        }
        let extractionResult: (status: Int32, entries: [(relativePath: String, diskURL: URL, bytes: Int64)], errorPath: String, unsupportedAudioCount: Int)
        extractionResult = try await Task.detached(priority: .userInitiated) {
            let callbackContext = LocalArchiveCallbackContext(onProgress: reportProgress)
            let limits = NeiroArchiveLimits(
                maximum_input_bytes: UInt64(16) * 1024 * 1024 * 1024,
                maximum_subtitle_bytes: UInt64(8) * 1024 * 1024 * 1024,
                maximum_output_bytes: UInt64(32) * 1024 * 1024 * 1024,
                maximum_decoded_bytes: UInt64(64) * 1024 * 1024 * 1024,
                maximum_memory_bytes: UInt64(192) * 1024 * 1024,
                maximum_dictionary_bytes: UInt64(128) * 1024 * 1024,
                maximum_staging_bytes: UInt64(32) * 1024 * 1024 * 1024,
                minimum_free_disk_bytes: UInt64(256) * 1024 * 1024,
                maximum_entries: 250_000,
                maximum_container_depth: 8,
                maximum_path_components: 32,
                maximum_path_bytes: 4_096,
                maximum_duration_seconds: 45 * 60
            )
            guard let job = neiro_archive_job_create(limits) else {
                throw LocalAudioImportFailure.ioError(NeiroLocalization.string("无法创建解压任务"))
            }
            defer {
                jobBox.detach(job)
                neiro_archive_job_destroy(job)
            }
            jobBox.attach(job)
            neiro_archive_job_set_mode(job, Int32(NEIRO_ARCHIVE_MODE_LOCAL_MEDIA.rawValue))
            neiro_archive_job_set_preserve_on_cancel(job, 0)
            if let passphrase, !passphrase.isEmpty {
                passphrase.withCString { ptr in
                    neiro_archive_job_set_passphrase(job, ptr)
                }
            }

            let unmanaged = Unmanaged.passRetained(callbackContext)
            defer { unmanaged.release() }
            let canonicalPath = readableArchiveURL.standardizedFileURL.resolvingSymlinksInPath().path
            let rc = canonicalPath.withCString { srcPtr in
                rawStagingDir.path.withCString { dstPtr in
                    neiro_archive_extract(job, srcPtr, dstPtr, localArchiveEventHandler, unmanaged.toOpaque())
                }
            }
            let errPath: String
            if let errPtr = neiro_archive_error_path(job) {
                errPath = String(cString: errPtr)
            } else {
                errPath = ""
            }
            return (rc, callbackContext.entries, errPath, callbackContext.unsupportedAudioCount)
        }.value

        try Task.checkCancellation()

        switch extractionResult.status {
        case Int32(NEIRO_ARCHIVE_OK.rawValue):
            for entry in extractionResult.entries {
                guard let safeTarget = Self.safeDestinationURL(root: stagingFilesDir, relativePath: entry.relativePath) else {
                    continue
                }
                try fileManager.createDirectory(at: safeTarget.deletingLastPathComponent(), withIntermediateDirectories: true)
                if fileManager.fileExists(atPath: safeTarget.path) {
                    try? fileManager.removeItem(at: safeTarget)
                }
                try fileManager.moveItem(at: entry.diskURL, to: safeTarget)
            }
            return extractionResult.unsupportedAudioCount
        case Int32(NEIRO_ARCHIVE_CANCELLED.rawValue):
            throw CancellationError()
        case Int32(NEIRO_ARCHIVE_ENCRYPTED.rawValue):
            let retryURL = preserveArchiveForEncryptedRetry(
                archiveURL: readableArchiveURL,
                volumeDirectory: preserveDirectoryForRetry,
                displayName: displayName,
                inboxURLs: inboxURLs
            )
            throw LocalAudioImportFailure.encrypted(
                sourceURL: retryURL,
                displayName: displayName,
                fromInbox: fromInbox,
                wrongPassword: passphrase != nil
            )
        case Int32(NEIRO_ARCHIVE_MULTIVOLUME.rawValue):
            var missingName = extractionResult.errorPath.isEmpty
                ? ""
                : URL(fileURLWithPath: extractionResult.errorPath).lastPathComponent
            // 单包临时副本命名为 `input.<ext>`，若 UnRAR 报缺少 `input.r00` 等，还原为真实作品名前缀。
            if missingName.lowercased().hasPrefix("input."),
               let dot = missingName.firstIndex(of: ".") {
                let extPart = String(missingName[dot...])
                let stem = URL(fileURLWithPath: displayName).deletingPathExtension().lastPathComponent
                if !stem.isEmpty {
                    missingName = "\(stem)\(extPart)"
                }
            }
            throw LocalAudioImportFailure.multivolume(missingName)
        case Int32(NEIRO_ARCHIVE_LIMIT.rawValue):
            throw LocalAudioImportFailure.insufficientSpace(requiredText: ByteFormatter.humanReadable(max(estimatedSize, 512 * 1024 * 1024)))
        default:
            throw LocalAudioImportFailure.corrupt(displayName)
        }
    }

    /// 遇到加密包时把当前已准备好的单包或全套分卷目录转存至持久化重试目录，支持多次重试密码，无需再次申请外部文件授权。
    private func preserveArchiveForEncryptedRetry(archiveURL: URL,
                                                  volumeDirectory: URL?,
                                                  displayName: String,
                                                  inboxURLs: [URL]) -> URL {
        // 如果本身已在重试目录中（多次输错密码），直接复用。
        if let existingRetryDir = encryptedRetryDirectoryURL {
            let existingCanonical = existingRetryDir.standardizedFileURL.resolvingSymlinksInPath().path
            let archiveCanonical = archiveURL.standardizedFileURL.resolvingSymlinksInPath().path
            if archiveCanonical.hasPrefix(existingCanonical + "/") {
                return archiveURL
            }
        }
        cleanupEncryptedRetryDirectory()
        let retryDir = makeStagingDirectory(name: "encrypted-retry-\(UUID().uuidString)")
        do {
            try fileManager.createDirectory(at: retryDir, withIntermediateDirectories: true)
            let stagingRootCanonical = stagingRootURL().standardizedFileURL.resolvingSymlinksInPath().path
            let isInsideStaging: (URL) -> Bool = { url in
                let path = url.standardizedFileURL.resolvingSymlinksInPath().path
                return path.hasPrefix(stagingRootCanonical + "/")
            }
            let resultURL: URL
            if let volumeDirectory {
                let targetDir = retryDir.appendingPathComponent("Volumes", isDirectory: true)
                if isInsideStaging(volumeDirectory) {
                    do {
                        try fileManager.moveItem(at: volumeDirectory, to: targetDir)
                    } catch {
                        try fileManager.copyItem(at: volumeDirectory, to: targetDir)
                    }
                } else {
                    try fileManager.copyItem(at: volumeDirectory, to: targetDir)
                }
                resultURL = targetDir.appendingPathComponent(archiveURL.lastPathComponent, isDirectory: false)
            } else {
                let targetFile = retryDir.appendingPathComponent(archiveURL.lastPathComponent, isDirectory: false)
                if isInsideStaging(archiveURL) {
                    do {
                        try fileManager.moveItem(at: archiveURL, to: targetFile)
                    } catch {
                        try fileManager.copyItem(at: archiveURL, to: targetFile)
                    }
                } else {
                    try fileManager.copyItem(at: archiveURL, to: targetFile)
                }
                resultURL = targetFile
            }
            encryptedRetryDirectoryURL = retryDir
            encryptedRetryInboxURLs = inboxURLs
            encryptedRetryDisplayName = displayName
            return resultURL
        } catch {
            try? fileManager.removeItem(at: retryDir)
            return archiveURL
        }
    }

    private func cleanupEncryptedRetryDirectory() {
        if let dir = encryptedRetryDirectoryURL {
            try? fileManager.removeItem(at: dir)
            encryptedRetryDirectoryURL = nil
        }
        encryptedRetryInboxURLs = []
        encryptedRetryDisplayName = nil
    }

    private func copyEnumeratedDirectoryEntries(_ entries: [(source: URL, relative: String, bytes: Int64)],
                                                into stagingFilesDir: URL,
                                                itemName: String,
                                                index: Int,
                                                total: Int,
                                                estimatedSize: Int64,
                                                availableSpace: Int64,
                                                sessionID: UUID) async throws -> Int {
        var copiedBytes: Int64 = 0
        var audioCount = 0
        var subtitleCount = 0
        var filteredCount = 0
        var unsupportedAudioCount = 0

        for (idx, item) in entries.enumerated() {
            try Task.checkCancellation()
            let ext = LocalAudioSource.normalizedExtension(for: item.source)
            if LocalAudioSource.isUnsupportedAudioExtension(ext) {
                unsupportedAudioCount += 1
                filteredCount += 1
                continue
            }
            let retain = LocalAudioSource.isPlayableAudioExtension(ext)
                || LocalAudioSource.isSubtitleExtension(ext)
                || LocalAudioSource.isImageExtension(ext)
            if !retain {
                filteredCount += 1
                continue
            }
            if LocalAudioSource.isPlayableAudioExtension(ext) { audioCount += 1 }
            else if LocalAudioSource.isSubtitleExtension(ext) { subtitleCount += 1 }

            if let target = Self.safeDestinationURL(root: stagingFilesDir, relativePath: item.relative) {
                try await Self.coordinatedCopy(from: item.source, to: target)
            }
            copiedBytes += item.bytes
            if activeSessionID == sessionID, idx % 4 == 0 || idx == entries.count - 1 {
                stage = .extracting(LocalAudioImportProgress(
                    itemName: itemName,
                    queueIndex: index,
                    queueTotal: total,
                    decodedBytes: copiedBytes,
                    estimatedTotalBytes: max(estimatedSize, copiedBytes),
                    audioCount: audioCount,
                    subtitleCount: subtitleCount,
                    filteredCount: filteredCount,
                    currentMemberPath: item.relative,
                    availableFreeBytes: availableSpace
                ))
            }
        }
        return unsupportedAudioCount
    }

    private nonisolated static func enumerateDirectoryFiles(at sourceURL: URL) throws -> [(source: URL, relative: String, bytes: Int64)] {
        var collected: [(URL, String, Int64)] = []
        let coordinator = NSFileCoordinator()
        var coordError: NSError?
        coordinator.coordinate(readingItemAt: sourceURL, options: .withoutChanges, error: &coordError) { scopedURL in
            let fm = FileManager.default
            let basePath = scopedURL.standardizedFileURL.resolvingSymlinksInPath().path
            let basePrefix = basePath.hasSuffix("/") ? basePath : basePath + "/"
            guard let enumerator = fm.enumerator(
                at: scopedURL,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            ) else { return }
            for case let fileURL as URL in enumerator {
                let values = try? fileURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey])
                if values?.isSymbolicLink == true {
                    if values?.isDirectory == true { enumerator.skipDescendants() }
                    continue
                }
                if values?.isDirectory == true { continue }
                let path = fileURL.standardizedFileURL.resolvingSymlinksInPath().path
                guard path.hasPrefix(basePrefix) else { continue }
                let rel = String(path.dropFirst(basePrefix.count))
                let parts = rel.split(separator: "/").map(String.init)
                if parts.contains(where: { LocalAudioSource.isIgnoredJunkComponent($0) }) { continue }
                collected.append((fileURL, rel, Int64(values?.fileSize ?? 0)))
            }
        }
        if let coordError { throw coordError }
        return collected
    }

    private nonisolated static func coordinatedSniffArchiveExtension(at sourceURL: URL) -> String? {
        let coordinator = NSFileCoordinator()
        var coordError: NSError?
        var detected: String?
        coordinator.coordinate(readingItemAt: sourceURL, options: .withoutChanges, error: &coordError) { scopedURL in
            detected = LocalAudioArchiveVolumePlanner.sniffArchiveFormatExtension(at: scopedURL)
        }
        return detected
    }

    private nonisolated static func concatenateByteSplitVolumes(
        urls: [URL],
        into destinationURL: URL,
        onProgress: @escaping @Sendable (Int64) -> Void
    ) async throws {
        try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            if fm.fileExists(atPath: destinationURL.path) {
                try? fm.removeItem(at: destinationURL)
            }
            guard fm.createFile(atPath: destinationURL.path, contents: nil) else {
                throw LocalAudioImportFailure.ioError(NeiroLocalization.string("无法创建分卷合并文件"))
            }
            let outHandle = try FileHandle(forUpdating: destinationURL)
            defer { try? outHandle.close() }

            var totalWritten: Int64 = 0
            let chunkSize = 1024 * 1024
            var lastReportAt = ContinuousClock.now

            for volumeURL in urls {
                try Task.checkCancellation()
                let coordinator = NSFileCoordinator()
                var coordError: NSError?
                var readError: Error?
                coordinator.coordinate(readingItemAt: volumeURL, options: .withoutChanges, error: &coordError) { scopedURL in
                    do {
                        let reader = try FileHandle(forReadingFrom: scopedURL)
                        defer { try? reader.close() }
                        while true {
                            try Task.checkCancellation()
                            guard let chunk = try reader.read(upToCount: chunkSize), !chunk.isEmpty else {
                                break
                            }
                            try outHandle.write(contentsOf: chunk)
                            totalWritten += Int64(chunk.count)
                            let now = ContinuousClock.now
                            if now - lastReportAt >= .milliseconds(90) {
                                lastReportAt = now
                                onProgress(totalWritten)
                            }
                        }
                    } catch {
                        readError = error
                    }
                }
                if let coordError { throw coordError }
                if let readError { throw readError }
            }
            onProgress(totalWritten)
        }.value
    }

    // MARK: - 文件安全与清理辅助

    private nonisolated static func safeDestinationURL(root: URL, relativePath: String) -> URL? {
        let components = relativePath.split(separator: "/").map(String.init)
        guard !components.isEmpty else { return nil }
        var sanitized: [String] = []
        sanitized.reserveCapacity(components.count)
        for comp in components {
            if comp.isEmpty || comp == "." || comp == ".." {
                return nil
            }
            sanitized.append(comp.replacingOccurrences(of: ":", with: "_"))
        }
        var url = root
        for comp in sanitized.dropLast() {
            url.appendPathComponent(comp, isDirectory: true)
        }
        url.appendPathComponent(sanitized.last!, isDirectory: false)
        return url
    }

    private nonisolated static func resolveReadableArchiveFileURL(
        from sourceURL: URL,
        preferredExtension: String,
        tempDirectory: URL
    ) async throws -> URL {
        try await Task.detached(priority: .userInitiated) {
            let coordinator = NSFileCoordinator()
            var coordError: NSError?
            var copyError: Error?
            let safeExt = preferredExtension.isEmpty ? "bin" : preferredExtension
            let copiedURL = tempDirectory.appendingPathComponent("input.\(safeExt)", isDirectory: false)
            coordinator.coordinate(readingItemAt: sourceURL, options: .withoutChanges, error: &coordError) { scopedURL in
                do {
                    let homeCanonical = URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath().path
                    let scopedCanonical = scopedURL.standardizedFileURL.resolvingSymlinksInPath().path
                    if FileManager.default.isReadableFile(atPath: scopedCanonical),
                       scopedCanonical.hasPrefix(homeCanonical + "/"),
                       scopedURL.pathExtension.lowercased() == safeExt.lowercased() {
                        // 已处于本应用可直读容器且扩展名一致时直接原址流式解包，节省一半瞬时空间。
                        return
                    }
                    try FileManager.default.copyItem(at: scopedURL, to: copiedURL)
                } catch {
                    copyError = error
                }
            }
            if let coordError { throw coordError }
            if let copyError { throw copyError }
            return FileManager.default.fileExists(atPath: copiedURL.path) ? copiedURL : sourceURL
        }.value
    }

    private nonisolated static func coordinatedCopy(from source: URL, to destination: URL) async throws {
        try await Task.detached(priority: .userInitiated) {
            let coordinator = NSFileCoordinator()
            var coordError: NSError?
            var copyError: Error?
            coordinator.coordinate(readingItemAt: source, options: .withoutChanges, error: &coordError) { scopedURL in
                do {
                    let fm = FileManager.default
                    try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                    if fm.fileExists(atPath: destination.path) {
                        try? fm.removeItem(at: destination)
                    }
                    try fm.copyItem(at: scopedURL, to: destination)
                } catch {
                    copyError = error
                }
            }
            if let coordError { throw coordError }
            if let copyError { throw copyError }
        }.value
    }

    private nonisolated static func estimatedSourceBytes(at url: URL, isDirectory: Bool) -> Int64 {
        if !isDirectory {
            return Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        guard let enumr = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var sum: Int64 = 0
        for case let f as URL in enumr {
            if let v = try? f.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
               v.isRegularFile == true, let size = v.fileSize {
                sum += Int64(size)
            }
        }
        return sum
    }

    private nonisolated static func availableDiskBytes() -> Int64 {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory())
        let values = try? base.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage ?? 0
    }

    private func stagingRootURL() -> URL {
        fileManager.temporaryDirectory.appendingPathComponent("NeiroLocalImportStaging", isDirectory: true)
    }

    private func makeStagingDirectory(name: String) -> URL {
        let root = stagingRootURL()
        try? fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        return root.appendingPathComponent(name, isDirectory: true)
    }

    private func cleanupPendingCandidates() {
        if case .confirming(let list) = stage {
            cleanupCandidates(list)
        }
    }

    private func cleanupCandidates(_ candidates: [LocalImportCandidate]) {
        for item in candidates {
            try? fileManager.removeItem(at: item.stagedWorkDirectoryURL)
        }
    }

    private func discardOwnedTempPickerCopies() {
        guard !ownedTempPickerURLs.isEmpty else { return }
        let urls = ownedTempPickerURLs
        ownedTempPickerURLs.removeAll()
        for url in urls {
            LocalAudioPickerTemporaryCopy.discard(url)
        }
    }
}
