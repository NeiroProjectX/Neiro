import Foundation
import Observation

@Observable
@MainActor
final class SubtitleLibraryStore {
    static let shared = SubtitleLibraryStore(deferInitialLoad: true)
    nonisolated private static let compressedIndexMagic = Data("NEIRO_SUB_IDX_LZFSE_1\n".utf8)
    nonisolated private static let maximumIndexBytes = 128 * 1024 * 1024
    nonisolated private static let maximumReadableIndexBytes = 256 * 1024 * 1024
    nonisolated private static let maximumDecodedIndexBytes = 512 * 1024 * 1024

    private(set) var snapshot = SubtitleLibrarySnapshot()
    private(set) var error: String?
    private(set) var isHydrating = false
    private(set) var isLoading = false
    private(set) var isRemoving = false
    private(set) var importProgress: String?
    private(set) var importPhase: SubtitleArchiveProgress.Phase?
    private(set) var importProcessedCount = 0
    private(set) var importTotalCount: Int?
    private(set) var importCurrentPath: String?
    private(set) var lastImportReport: SubtitleImportReport?
    private(set) var pendingImportNoticeID: String?
    var revision: UInt64 { snapshot.revision }
    var assetByteCount: Int64 { browseProjection.totalAssetByteCount }
    var browseProjection: SubtitleLibraryBrowseProjection {
        if let latestBrowseProjection, latestBrowseProjection.revision == revision { return latestBrowseProjection.value }
        let value = SubtitleLibraryBrowseProjection(snapshot: snapshot)
        latestBrowseProjection = (revision, value)
        return value
    }
    var importCoordinator: SubtitleImportCoordinator {
        if let retainedImportCoordinator { return retainedImportCoordinator }
        let coordinator = SubtitleImportCoordinator(library: self)
        retainedImportCoordinator = coordinator
        return coordinator
    }

    @ObservationIgnored private let directory: URL
    @ObservationIgnored private let localWorksDirectoryOverride: URL?
    @ObservationIgnored private let importService: SubtitleImportService
    @ObservationIgnored private let writeIndex: (Data, URL) throws -> Void
    @ObservationIgnored private let reclaimAssets: ((URL, SubtitleLibrarySnapshot) throws -> Void)?
    @ObservationIgnored private var retainedImportCoordinator: SubtitleImportCoordinator?
    @ObservationIgnored var _testBeforeBackgroundPreparation: (@Sendable () async -> Void)?
    /// 索引不可读（损坏、超限或校验失败）时保存失败原因。它是唯一的只读门槛：非空即拒绝一切修改。
    /// 这里刻意不标 `@ObservationIgnored`，下面的只读状态才能被视图观察到。
    private var storageFailure: String?
    /// 索引不可读时为 true：库拒绝所有修改，只有 `discardUnreadableLibrary()` 能恢复写入。
    /// `storageFailure` 本身保持私有，视图只能通过这个语义化入口决定是否展示修复入口。
    var isStorageUnavailable: Bool { storageFailure != nil }
    /// 索引不可读时初始化清理导入暂存的告警。与失败原因分开保存，避免两件事挤进同一条消息。
    private(set) var storageRecoveryWarnings: [String] = []
    @ObservationIgnored private var importTask: Task<SubtitlePreparedImport, Error>?
    @ObservationIgnored private var activeImportID: String?
    @ObservationIgnored private var importCancellationRequested = false
    @ObservationIgnored private var encodingGenerations: [String: UInt64] = [:]
    @ObservationIgnored private var latestMatch: (key: String, revision: UInt64, value: SubtitleMatchResolution)?
    @ObservationIgnored private var latestBrowseProjection: (revision: UInt64, value: SubtitleLibraryBrowseProjection)?
    @ObservationIgnored private var latestMatchIndex: (revision: UInt64, value: SubtitleMatchLookupIndex)?
    @ObservationIgnored private var latestAssetsByID: (revision: UInt64, values: [String: SubtitleLibraryAsset])?
    @ObservationIgnored private var initialLoadTask: Task<Void, Never>?

    private struct InitialLoadResult: Sendable {
        let snapshot: SubtitleLibrarySnapshot
        let browseProjection: SubtitleLibraryBrowseProjection
        let matchIndex: SubtitleMatchLookupIndex
        let errorMessage: String?
        let storageFailure: String?
        let storageRecoveryWarnings: [String]
    }

    init(directory: URL? = nil, importService: SubtitleImportService = SubtitleImportService(),
         deferInitialLoad: Bool = false,
         localWorksDirectory: URL? = nil,
         reclaimAssets: ((URL, SubtitleLibrarySnapshot) throws -> Void)? = nil,
         writeIndex: @escaping (Data, URL) throws -> Void = { data, url in
             try data.write(to: url, options: .atomic)
         }) {
        self.directory = directory ?? SubtitleLibraryPaths.directory(in: .applicationSupportDirectory)
        self.localWorksDirectoryOverride = localWorksDirectory
        self.importService = importService
        self.writeIndex = writeIndex
        self.reclaimAssets = reclaimAssets
        do {
            for component in ["Index", "Assets", "Imports"] {
                try FileManager.default.createDirectory(at: self.directory.appendingPathComponent(component, isDirectory: true),
                                                        withIntermediateDirectories: true)
            }
        } catch {
            let message = "字幕库无法读取，已暂停修改并保留原数据：\(NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试"))"
            storageFailure = message
            self.error = message
            storageRecoveryWarnings = SubtitleImportService.discardAllStaging(directory: self.directory)
            return
        }

        let storeDirectory = self.directory
        if deferInitialLoad {
            isHydrating = true
            initialLoadTask = Task { @MainActor [weak self] in
                let result = await Task.detached(priority: .userInitiated) {
                    Self.loadInitialState(directory: storeDirectory, validateEntryHashes: false)
                }.value
                self?.applyInitialLoadResult(result)
            }
        } else {
            let result = Self.loadInitialState(directory: storeDirectory, validateEntryHashes: true)
            applyInitialLoadResult(result)
        }
    }

    func waitForInitialLoadIfNeeded() async {
        if let initialLoadTask { await initialLoadTask.value }
    }

    private func applyInitialLoadResult(_ result: InitialLoadResult) {
        initialLoadTask = nil
        isHydrating = false
        if let failure = result.storageFailure {
            storageFailure = failure
            error = failure
            storageRecoveryWarnings = result.storageRecoveryWarnings
            return
        }
        snapshot = result.snapshot
        latestBrowseProjection = (result.snapshot.revision, result.browseProjection)
        latestMatchIndex = (result.snapshot.revision, result.matchIndex)
        if let message = result.errorMessage { error = message }
    }

    nonisolated private static func loadInitialState(directory: URL, validateEntryHashes: Bool) -> InitialLoadResult {
        var loaded = SubtitleLibrarySnapshot()
        let indexURL = directory.appendingPathComponent("Index/library.json")
        do {
            if FileManager.default.fileExists(atPath: indexURL.path) {
                let size = try indexURL.resourceValues(forKeys: [.fileSizeKey]).fileSize
                guard let size, size <= Self.maximumReadableIndexBytes else {
                    throw SubtitleLibraryError.invalid("字幕索引超过可读取大小，原数据已保留。")
                }
                let rawData = try Data(contentsOf: indexURL, options: .mappedIfSafe)
                let isCompressed = rawData.starts(with: compressedIndexMagic)
                let indexData = try Self.decodeIndexData(rawData)
                loaded = try JSONDecoder().decode(SubtitleLibrarySnapshot.self, from: indexData)
                // 仅在同步校验或旧版未压缩索引时重算逐条哈希，已压缩索引在后台加载阶段做结构与引用校验。
                let level: ValidationLevel = (validateEntryHashes || !isCompressed) ? .full : .commit
                try Self.validate(loaded, level: level)
            }
        } catch {
            let message = "字幕库无法读取，已暂停修改并保留原数据：\(NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试"))"
            // 只回收 Imports/ 暂存残留，缺少可信索引时绝不触碰 Assets/。
            let warnings = SubtitleImportService.discardAllStaging(directory: directory)
            return InitialLoadResult(snapshot: SubtitleLibrarySnapshot(),
                                     browseProjection: SubtitleLibraryBrowseProjection(snapshot: SubtitleLibrarySnapshot()),
                                     matchIndex: SubtitleMatchLookupIndex(snapshot: SubtitleLibrarySnapshot()),
                                     errorMessage: nil, storageFailure: message, storageRecoveryWarnings: warnings)
        }
        var recoveryError: String?
        do {
            let warnings = try SubtitleImportService.recover(directory: directory, snapshot: loaded)
            if !warnings.isEmpty { recoveryError = warnings.joined(separator: "\n") }
        } catch {
            recoveryError = "字幕库已读取，未完成暂存清理：\(NetworkErrorText.message(for: error, fallback: "本地文件操作失败，请重试"))"
        }
        return InitialLoadResult(snapshot: loaded,
                                 browseProjection: SubtitleLibraryBrowseProjection(snapshot: loaded),
                                 matchIndex: SubtitleMatchLookupIndex(snapshot: loaded),
                                 errorMessage: recoveryError, storageFailure: nil, storageRecoveryWarnings: [])
    }

    func importArchive(url: URL, preservePartialOnCancel: Bool = false) async throws -> SubtitleImportReport {
        await waitForInitialLoadIfNeeded()
        try ensureWritable()
        guard !isLoading else { throw SubtitleLibraryError.unavailable("已有字幕包正在导入。") }
        guard !isRemoving else { throw SubtitleLibraryError.unavailable("字幕正在删除，请稍后再导入。") }
        let importID = UUID().uuidString
        let directory = self.directory
        let existingAssets = snapshot.assets
        let service = importService
        let progressRelay = SubtitleImportProgressRelay()
        isLoading = true
        error = nil
        lastImportReport = nil
        pendingImportNoticeID = nil
        importCancellationRequested = false
        importProgress = "正在复制压缩包…"
        importPhase = .extracting
        importProcessedCount = 0
        importTotalCount = nil
        importCurrentPath = nil
        activeImportID = importID
        defer {
            progressRelay.finish()
            isLoading = false
            importTask = nil
            activeImportID = nil
            importProgress = nil
            importPhase = nil
            importProcessedCount = 0
            importTotalCount = nil
            importCurrentPath = nil
        }

        let accumulator = StreamingImportAccumulator(wasAlreadyImportedAtStart: snapshot.packages.contains {
            SubtitleContentHash.isValid($0.id) && url.lastPathComponent == $0.fileName
        })
        let batchHandler: @Sendable (SubtitlePreparedImport) async throws -> Void = { [weak self] slice in
            guard let self else { return }
            let sliceReport = try await self.commitPreparedSliceOffMain(slice, mergePackageDiagnostics: true)
            accumulator.record(
                sliceReport,
                workGroups: slice.groups.map(\.id),
                assetIDs: slice.assets.map(\.asset.id),
                synchronizedAssetIDs: slice.assets.filter(\.asset.isSynchronized).map(\.asset.id),
                diagnostics: slice.package.diagnostics
            )
        }
        let onBatch: (@Sendable (SubtitlePreparedImport) async throws -> Void)? = preservePartialOnCancel ? batchHandler : nil

        let task = Task.detached(priority: .utility) { [weak self] in
            try await service.prepare(archiveURL: url, libraryDirectory: directory, importID: importID,
                                      existingAssets: existingAssets,
                                      preservePartialOnCancel: preservePartialOnCancel,
                                      onBatch: onBatch) { progress in
                guard progressRelay.offer(progress) else { return }
                Task { @MainActor [weak self] in
                    guard let progress = progressRelay.take(), self?.activeImportID == importID else { return }
                    self?.importPhase = progress.phase
                    self?.importProcessedCount = progress.entriesProcessed
                    self?.importTotalCount = progress.totalEntries
                    self?.importCurrentPath = progress.currentPath
                    switch progress.phase {
                    case .extracting:
                        self?.importProgress = "已解包 \(progress.entriesProcessed) 项 · \(progress.currentPath)"
                    case .processing:
                        if let total = progress.totalEntries, total > 0 {
                            self?.importProgress = "已处理 \(progress.entriesProcessed)/\(total) 项 · \(progress.currentPath)"
                        } else {
                            self?.importProgress = "已处理 \(progress.entriesProcessed) 项 · \(progress.currentPath)"
                        }
                    }
                }
            }
        }
        importTask = task
        let prepared: SubtitlePreparedImport
        var report: SubtitleImportReport
        do {
            prepared = try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
            if !prepared.wasPartial {
                try Task.checkCancellation()
                guard !task.isCancelled, !importCancellationRequested else { throw CancellationError() }
            }
            progressRelay.finish()
            importProgress = "正在保存字幕索引…"
            if preservePartialOnCancel && accumulator.hasCommittedSlices {
                report = accumulator.buildFinalReport(
                    packageID: prepared.package.id,
                    fileName: prepared.package.fileName,
                    wasPartial: prepared.wasPartial
                )
            } else {
                while true {
                    let baseRevision = revision
                    let current = snapshot
                    let merged = try await Self.prepareOffMain(before: _testBeforeBackgroundPreparation) {
                        let merged = Self.merge(prepared, into: current)
                        return (index: try Self.encode(merged.snapshot, after: baseRevision,
                                                       prepareBrowse: true, validation: .commit), report: merged.report)
                    }
                    if !prepared.wasPartial {
                        try Task.checkCancellation()
                        guard !task.isCancelled, !importCancellationRequested else { throw CancellationError() }
                    }
                    // 手动选择或偏移可能并发更新，提交前必须重新合并，不能覆盖。
                    guard revision == baseRevision else { continue }
                    try publish(merged.index)
                    report = merged.report
                    if prepared.wasPartial {
                        report.wasPartial = true
                    }
                    break
                }
            }
        } catch {
            let original = error
            let current = snapshot
            do {
                try await Task.detached(priority: .utility) {
                    try SubtitleImportService.discard(importID: importID, directory: directory, snapshot: current)
                }.value
            } catch {
                self.error = "\(NetworkErrorText.message(for: original, fallback: "本地文件操作失败，请重试"))\n导入暂存已保留，稍后恢复清理：\(NetworkErrorText.message(for: error, fallback: "本地文件操作失败，请重试"))"
            }
            if preservePartialOnCancel && accumulator.hasCommittedSlices && original is CancellationError {
                let partialReport = accumulator.buildFinalReport(
                    packageID: snapshot.packages.last?.id ?? "",
                    fileName: url.lastPathComponent,
                    wasPartial: true
                )
                lastImportReport = partialReport
                return partialReport
            }
            if self.error == nil, !(original is CancellationError) {
                self.error = NetworkErrorText.message(for: original, fallback: "本地文件操作失败，请重试")
                NeiroLogger(category: "Subtitle").error("字幕包导入失败: \(url.lastPathComponent)", detail: original.localizedDescription)
            }
            throw original
        }

        // 索引提交成功后，暂存清理失败只记录诊断，不回滚已完成的导入。
        let committed = snapshot
        do {
            try await Task.detached(priority: .utility) {
                try SubtitleImportService.complete(importID: importID, directory: directory, snapshot: committed)
            }.value
        } catch {
            let message = "字幕已入库，导入暂存尚未清理：\(NetworkErrorText.message(for: error, fallback: "本地文件操作失败，请重试"))"
            self.error = message
            report = SubtitleImportReport(packageID: report.packageID, fileName: report.fileName,
                addedAssets: report.addedAssets, reusedAssets: report.reusedAssets, addedEntries: report.addedEntries,
                workGroups: report.workGroups, synchronizedAssets: report.synchronizedAssets,
                reviewAssets: report.reviewAssets, wasAlreadyImported: report.wasAlreadyImported,
                diagnostics: report.diagnostics + [.init(path: report.fileName, message: message)],
                repairedAssets: report.repairedAssets, wasPartial: report.wasPartial)
        }
        lastImportReport = report
        pendingImportNoticeID = importID
        NeiroLogger(category: "Subtitle").info("字幕包导入完成: \(report.fileName) (新增 \(report.addedEntries) 条)")
        return report
    }

    func cancelImport() {
        guard isLoading else { return }
        // 取消标记保留到发布前，覆盖已解压但仍在后台编码的阶段。
        importCancellationRequested = true
        importTask?.cancel()
    }

    func dismissImportNotice(id: String) {
        guard pendingImportNoticeID == id else { return }
        pendingImportNoticeID = nil
    }

    /// 索引不可读（损坏、超出大小上限或校验失败）时唯一的修复入口。
    ///
    /// 只在索引不可读时可用：先保留旧索引，再重置为空库并恢复写入。
    /// 不删除 `Assets/`，避免没有可信索引时误删字幕文件；`Imports/` 由启动清理负责。
    @discardableResult
    func discardUnreadableLibrary() throws -> URL? {
        guard !isHydrating else {
            throw SubtitleLibraryError.unavailable("字幕索引正在加载，请稍候再试。")
        }
        guard storageFailure != nil else {
            throw SubtitleLibraryError.unavailable("字幕库当前可以正常读取，无需修复。")
        }
        let indexURL = directory.appendingPathComponent("Index/library.json")
        var preserved: URL?
        if FileManager.default.fileExists(atPath: indexURL.path) {
            let values = try indexURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else {
                // 非普通文件时宁可让用户手动处理，也不移动：可能跟随链接离开受管目录。
                throw SubtitleLibraryError.invalid("字幕索引不是普通文件，未移动。请检查 Index 目录后重试。")
            }
            let destination = Self.unreadableIndexDestination(for: indexURL)
            try FileManager.default.moveItem(at: indexURL, to: destination)
            preserved = destination
        }
        snapshot = SubtitleLibrarySnapshot()
        latestBrowseProjection = nil
        latestMatchIndex = nil
        latestMatch = nil
        storageFailure = nil
        error = nil
        return preserved
    }

    /// 保留名按秒生成，同一秒内再次修复时追加序号，避免覆盖上一次保留的索引。
    /// ISO8601 时间戳里的冒号在文件管理器里会显示成路径分隔符，统一替换成短横线。
    nonisolated private static func unreadableIndexDestination(for indexURL: URL, now: Date = Date()) -> URL {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let stamp = formatter.string(from: now).replacingOccurrences(of: ":", with: "-")
        let parent = indexURL.deletingLastPathComponent()
        let base = "\(indexURL.lastPathComponent).unreadable-\(stamp)"
        var candidate = parent.appendingPathComponent(base)
        var suffix = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = parent.appendingPathComponent("\(base)-\(suffix)")
            suffix += 1
        }
        return candidate
    }

    func assetSource(id: String) throws -> SubtitleSource {
        guard let asset = asset(forID: id) else {
            throw SubtitleLibraryError.missingAsset(id)
        }
        try SubtitleImportService.validateAssetPath(asset)
        let url = directory.appendingPathComponent(asset.relativeStoragePath)
        guard FileManager.default.fileExists(atPath: url.path) else { throw SubtitleLibraryError.missingAsset(id) }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              values.fileSize.map(Int64.init) == asset.byteCount else {
            throw SubtitleLibraryError.invalid("受管字幕已损坏，请重新导入来源压缩包。")
        }
        return .local(assetID: asset.id, fileURL: url, revision: revision, encoding: asset.encoding)
    }

    func resolution(for context: SubtitleTrackContext?, remoteURL: String?) -> SubtitleResolvedSelection {
        let binding = context.flatMap { context in snapshot.bindings.first { $0.id == context.stableKey } }
        let selection = binding?.selection ?? .automatic
        let offset = binding?.offset ?? 0
        let remote = remoteSource(remoteURL, encoding: binding?.remoteEncoding ?? .automatic)
        let match = context.map { matchingCandidates(for: $0) }
            ?? SubtitleMatchResolution(automaticCandidate: nil, candidates: [], diagnostic: nil)
        func result(_ source: SubtitleSource?, _ status: SubtitleResolutionStatus, _ diagnostic: String? = nil) -> SubtitleResolvedSelection {
            SubtitleResolvedSelection(source: source, diagnostic: diagnostic, candidates: match.candidates,
                offset: offset, status: status, revision: revision, ruleVersion: SubtitleMatching.ruleVersion, selection: selection)
        }
        if let storageFailure { return result(remote, .unavailable, storageFailure) }
        switch selection {
        case .disabled: return result(nil, .disabled)
        case .remote:
            let isBundledLocal = (context?.workID ?? 0) < 0 || remoteURL?.lowercased().hasPrefix("file://") == true
            return result(remote, remote == nil ? .unavailable : .ready,
                          remote == nil ? (isBundledLocal ? "当前音轨没有可用的随附字幕。" : "当前音轨没有可用的在线字幕。") : nil)
        case .asset(let id):
            if match.candidates.contains(where: { $0.assetID == id }) {
                return localResolution(id: id, candidates: match.candidates, selection: selection, offset: offset)
            }
            if binding?.isDirectAsset == true,
               let asset = snapshot.assets.first(where: { $0.id == id }) {
                let entry = snapshot.entries.first(where: { $0.assetID == id })
                let pkgName = entry.flatMap { e in snapshot.packages.first(where: { $0.id == e.packageID })?.fileName } ?? ""
                let directCandidate = SubtitleMatchCandidate(
                    assetID: asset.id,
                    entryID: entry?.id ?? asset.id,
                    fileName: entry?.fileName ?? URL(fileURLWithPath: asset.relativeStoragePath).lastPathComponent,
                    relativePath: entry?.relativeTrackPath ?? "",
                    packageName: pkgName,
                    reason: NeiroLocalization.string("手动指定"),
                    isAutomaticMatch: false
                )
                return localResolution(id: id, candidates: [directCandidate] + match.candidates,
                                       selection: selection, offset: offset)
            }
            return result(nil, .missingAsset, "手动选择的字幕已没有当前作品的有效来源。")
        case .automatic:
            if let candidate = match.automaticCandidate {
                return localResolution(id: candidate.assetID, candidates: match.candidates, selection: selection, offset: offset)
            }
            if !match.candidates.isEmpty { return result(remote, .needsSelection, match.diagnostic) }
            if let context, snapshot.groups.contains(where: {
                $0.resolvedWork == nil && ($0.detectedSourceID == nil || $0.detectedSourceID == SubtitleRJ.normalized(context.sourceID))
            }) {
                return result(remote, .needsAssociation, "本地字幕已保存，仍有作品组等待关联或确认。")
            }
            if context == nil, !snapshot.entries.isEmpty, remote == nil {
                return result(nil, .unavailable, "缺少目录来源，请从作品页重新播放以匹配本地字幕")
            }
            return result(remote, remote == nil ? .none : .ready)
        }
    }

    func setSelection(_ selection: SubtitleSelection, for context: SubtitleTrackContext) throws {
        try mutate { next in
            try Self.validateContext(context)
            var confirmedAssociation = false
            var usesDirectAssetOverride = false
            if case .asset(let id) = selection {
                let hasExactGroup = next.groups.contains {
                    $0.resolvedWork?.catalogueID == context.catalogueID && $0.resolvedWork?.workID == context.workID
                }
                if !hasExactGroup {
                    let candidateGroups = SubtitleMatching.candidateGroups(for: context, in: next).filter { group in
                        next.entries.contains { $0.groupID == group.id && $0.assetID == id }
                    }
                    let unassociated = candidateGroups.filter { $0.resolvedWork == nil }
                    if !unassociated.isEmpty {
                        let verifiedTitle = next.verifiedWorks.first {
                            $0.catalogueID == context.catalogueID && $0.workID == context.workID
                        }?.title ?? ""
                        let work = SubtitleWorkReference(catalogueID: context.catalogueID,
                                                         workID: context.workID,
                                                         sourceID: context.sourceID,
                                                         title: verifiedTitle)
                        try Self.validateWork(work)
                        if !next.verifiedWorks.contains(where: { $0.identityKey == work.identityKey }) {
                            next.verifiedWorks.append(work)
                        }
                        let candidateIDs = Set(unassociated.map(\.id))
                        for index in next.groups.indices where candidateIDs.contains(next.groups[index].id) {
                            next.groups[index].resolvedWork = work
                            next.groups[index].isManuallyAssociated = true
                            next.groups[index].associationIssue = nil
                            next.groups[index].lookupMissed = false
                        }
                        confirmedAssociation = true
                    } else if !candidateGroups.isEmpty {
                        // 跨版本或跨站共享同 RJ 候选，使用音轨级直绑标记避免改写原作品组的关联归属。
                        usesDirectAssetOverride = true
                    }
                }
                let hasExactContribution = Self.hasContribution(assetID: id, for: context, in: next)
                guard hasExactContribution || usesDirectAssetOverride else {
                    throw SubtitleLibraryError.invalid("所选字幕不属于当前作品，需先关联作品组。")
                }
                let sourceGroups = Set(next.entries.filter { $0.assetID == id }.map(\.groupID))
                for index in next.groups.indices where sourceGroups.contains(next.groups[index].id) {
                    guard next.groups[index].resolvedWork?.catalogueID == context.catalogueID,
                          next.groups[index].resolvedWork?.workID == context.workID,
                          !next.groups[index].isManuallyAssociated else { continue }
                    // 用户确认后保留现有关联，即使后续发现同 RJ 的其他记录。
                    next.groups[index].isManuallyAssociated = true
                    confirmedAssociation = true
                }
            }
            if selection == .automatic,
               let existingIndex = next.bindings.firstIndex(where: { $0.id == context.stableKey }) {
                if next.bindings[existingIndex].offset == 0 && next.bindings[existingIndex].remoteEncoding == .automatic {
                    next.bindings.remove(at: existingIndex)
                    return true
                }
                guard next.bindings[existingIndex].selection != .automatic || next.bindings[existingIndex].isDirectAsset else {
                    return confirmedAssociation
                }
                next.bindings[existingIndex].selection = .automatic
                next.bindings[existingIndex].isDirectAssetBinding = nil
                return true
            }
            let index = Self.bindingIndex(for: context, in: &next)
            let targetDirect: Bool? = usesDirectAssetOverride ? true : nil
            guard next.bindings[index].selection != selection || next.bindings[index].isDirectAssetBinding != targetDirect else {
                return confirmedAssociation
            }
            next.bindings[index].selection = selection
            next.bindings[index].isDirectAssetBinding = targetDirect
            return true
        }
    }

    /// 从字幕库文档页直接将指定字幕资产绑定到某条播放音轨（支持自制未标注 RJ 或任意跨组字幕）。
    func bindAsset(_ assetID: String, to context: SubtitleTrackContext) throws {
        try mutate { next in
            try Self.validateContext(context)
            guard next.assets.contains(where: { $0.id == assetID }) else {
                throw SubtitleLibraryError.missingAsset(assetID)
            }
            let index = Self.bindingIndex(for: context, in: &next)
            guard next.bindings[index].selection != .asset(assetID) || next.bindings[index].isDirectAssetBinding != true else {
                return false
            }
            next.bindings[index].selection = .asset(assetID)
            next.bindings[index].isDirectAssetBinding = true
            return true
        }
    }

    func setOffset(_ offset: Double, for context: SubtitleTrackContext) throws {
        try mutate { next in
            try Self.validateContext(context)
            guard offset.isFinite else { throw SubtitleLibraryError.invalid("字幕偏移必须是有限数值。") }
            let index = Self.bindingIndex(for: context, in: &next)
            guard next.bindings[index].offset != offset else { return false }
            next.bindings[index].offset = offset
            return true
        }
    }

    func setRemoteEncoding(_ encoding: SubtitleTextEncoding, for context: SubtitleTrackContext) throws {
        try mutate { next in
            try Self.validateContext(context)
            let index = Self.bindingIndex(for: context, in: &next)
            guard next.bindings[index].remoteEncoding != encoding else { return false }
            next.bindings[index].remoteEncoding = encoding
            return true
        }
    }

    /// 解除指定音轨绑定：恢复为自动匹配；若无自定义偏移与远程编码则清理空记录。
    func clearTrackBindings(ids bindingIDs: Set<String>) throws {
        guard !bindingIDs.isEmpty else { return }
        try mutate { next in
            var changed = false
            var kept: [SubtitleTrackBinding] = []
            kept.reserveCapacity(next.bindings.count)
            for var binding in next.bindings {
                guard bindingIDs.contains(binding.id) else {
                    kept.append(binding)
                    continue
                }
                if binding.selection != .automatic || binding.isDirectAsset {
                    binding.selection = .automatic
                    binding.isDirectAssetBinding = nil
                    changed = true
                }
                if binding.selection == .automatic && binding.offset == 0 && binding.remoteEncoding == .automatic {
                    changed = true
                    continue
                }
                kept.append(binding)
            }
            if changed { next.bindings = kept }
            return changed
        }
    }

    func setEncoding(_ encoding: SubtitleTextEncoding, assetID: String) async throws {
        await waitForInitialLoadIfNeeded()
        try ensureWritable()
        guard let asset = snapshot.assets.first(where: { $0.id == assetID }) else {
            throw SubtitleLibraryError.missingAsset(assetID)
        }
        _ = try assetSource(id: assetID)
        let url = directory.appendingPathComponent(asset.relativeStoragePath)
        let generation = (encodingGenerations[assetID] ?? 0) &+ 1
        encodingGenerations[assetID] = generation
        do {
            let parsed = try await Task.detached(priority: .utility) { () -> (Bool, Double?, [String]) in
                let data = try Data(contentsOf: url, options: .mappedIfSafe)
                guard SubtitleContentHash.string(data) == assetID else {
                    throw SubtitleLibraryError.invalid("受管字幕校验失败，请重新导入来源压缩包。")
                }
                let document = try SubtitleTextDecoder.document(from: data, encoding: encoding, fileExtension: asset.format)
                return (document.isSynchronized, document.endingSeconds, document.diagnostics)
            }.value
            try Task.checkCancellation()
            guard encodingGenerations[assetID] == generation else { throw CancellationError() }
            try mutate { next in
                guard let index = next.assets.firstIndex(where: { $0.id == assetID }) else {
                    throw SubtitleLibraryError.missingAsset(assetID)
                }
                next.assets[index].encoding = encoding
                next.assets[index].isSynchronized = parsed.0
                next.assets[index].endingSeconds = parsed.1
                next.assets[index].parseIssue = parsed.2.isEmpty ? nil : parsed.2.joined(separator: "\n")
                return next.assets[index] != asset
            }
        } catch {
            if !(error is CancellationError) {
                self.error = NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试")
            }
            throw error
        }
    }

    func registerVerifiedWork(_ work: SubtitleWorkReference) throws {
        try mutate { next in try Self.mergeVerifiedWorks([work], into: &next) }
    }

    /// 播放主站作品时按需把当前作品登记进字幕库：先等待冷启动加载就绪，仅当本地存在可建立或更新关联的字幕组时才写盘。
    func registerPlaybackWorkIfRelevant(_ work: SubtitleWorkReference) async throws {
        await waitForInitialLoadIfNeeded()
        guard !snapshot.verifiedWorks.contains(work),
              browseProjection.hasPendingPlaybackAssociation(for: work) else { return }
        try await registerVerifiedWorks([work])
    }

    func registerVerifiedWorks(_ works: [SubtitleWorkReference]) async throws {
        await waitForInitialLoadIfNeeded()
        try ensureWritable()
        guard !works.isEmpty else { return }
        do {
            while true {
                try Task.checkCancellation()
                let baseRevision = revision
                let current = snapshot
                // 匹配检查点的高频提交：条目未被触碰，跳过逐条 stableID 重算。
                let encoded = try await Self.prepareOffMain(before: _testBeforeBackgroundPreparation) { () throws -> PreparedIndex? in
                    var next = current
                    guard try Self.mergeVerifiedWorks(works, into: &next) else { return nil }
                    return try Self.encode(next, after: baseRevision, prepareBrowse: true, validation: .commit)
                }
                try Task.checkCancellation()
                guard revision == baseRevision else { continue }
                guard let encoded else { return }
                try publish(encoded)
                return
            }
        } catch {
            if !(error is CancellationError) {
                self.error = NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试")
            }
            throw error
        }
    }

    /// 把权威端点确认未收录的 RJ 标记到对应作品组；自动匹配从此跳过它们。
    func markLookupMisses(sourceIDs: Set<String>) async throws {
        await waitForInitialLoadIfNeeded()
        try ensureWritable()
        guard !sourceIDs.isEmpty else { return }
        try await mutateOffMain { snapshot in
            var changed = false
            for index in snapshot.groups.indices
            where snapshot.groups[index].resolvedWork == nil && !snapshot.groups[index].lookupMissed {
                if let source = snapshot.groups[index].detectedSourceID, sourceIDs.contains(source) {
                    snapshot.groups[index].lookupMissed = true
                    changed = true
                }
            }
            return changed
        }
    }

    /// 复位全部未收录标记，让自动匹配重新尝试这些 RJ。
    func resetLookupMisses() async throws {
        await waitForInitialLoadIfNeeded()
        guard snapshot.groups.contains(where: \.lookupMissed) else { return }
        try await mutateOffMain { snapshot in
            var changed = false
            for index in snapshot.groups.indices where snapshot.groups[index].lookupMissed {
                snapshot.groups[index].lookupMissed = false
                changed = true
            }
            return changed
        }
    }

    /// 组标记类批量修改：离线准备 + 修订号重试，避免大索引时在主线程编码。
    private func mutateOffMain(_ change: @escaping @Sendable (inout SubtitleLibrarySnapshot) -> Bool) async throws {
        do {
            while true {
                try Task.checkCancellation()
                let baseRevision = revision
                let current = snapshot
                let encoded = try await Self.prepareOffMain(before: _testBeforeBackgroundPreparation) { () throws -> PreparedIndex? in
                    var next = current
                    guard change(&next) else { return nil }
                    return try Self.encode(next, after: baseRevision, prepareBrowse: true)
                }
                try Task.checkCancellation()
                guard revision == baseRevision else { continue }
                guard let encoded else { return }
                try publish(encoded)
                return
            }
        } catch {
            if !(error is CancellationError) {
                self.error = NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试")
            }
            throw error
        }
    }

    func associateGroup(id: String, with work: SubtitleWorkReference) throws {
        try associateGroups(ids: [id], with: work)
    }

    func associateGroups(ids: Set<String>, with work: SubtitleWorkReference) throws {
        try mutate { next in
            try Self.validateWork(work)
            let indices = next.groups.indices.filter { ids.contains(next.groups[$0].id) }
            guard !ids.isEmpty, indices.count == ids.count else {
                throw SubtitleLibraryError.invalid("字幕作品组已不存在。")
            }
            next.verifiedWorks.removeAll { $0.identityKey == work.identityKey }
            next.verifiedWorks.append(work)
            for index in indices {
                next.groups[index].resolvedWork = work
                next.groups[index].isManuallyAssociated = true
                next.groups[index].associationIssue = nil
            }
            Self.associateVerifiedGroups(in: &next)
            Self.pruneBindings(in: &next)
            return true
        }
    }

    func removePackage(id: String) throws {
        try removeSubtitles(.package(id))
    }

    /// 按内容删除其在各批次和作品组中的关联。
    func removeAssets(ids: Set<String>) throws {
        try removeSubtitles(.assets(ids))
    }

    /// 按来源删除时，其他条目仍在使用的相同内容会保留。
    func removeEntries(ids: Set<String>) throws {
        try removeSubtitles(.entries(ids))
    }

    func removeEntriesInBackground(ids: Set<String>) async throws {
        await waitForInitialLoadIfNeeded()
        try ensureCanRemove()
        guard !ids.isEmpty else { return }
        isRemoving = true
        defer { isRemoving = false }
        let scope = RemovalScope.entries(ids)
        do {
            while true {
                try Task.checkCancellation()
                let baseRevision = revision
                let current = snapshot
                let prepared = try await Self.prepareOffMain(before: _testBeforeBackgroundPreparation) { () throws -> (PreparedIndex, Set<String>)? in
                    guard let removal = try Self.removing(scope, from: current) else { return nil }
                    return (try Self.encode(removal.snapshot, after: baseRevision, prepareBrowse: true), removal.removedAssetIDs)
                }
                try Task.checkCancellation()
                guard revision == baseRevision else { continue }
                guard let (index, removedAssetIDs) = prepared else { return }
                try publish(index)
                didRemoveAssets(removedAssetIDs)
                break
            }
            await reclaimAfterBackgroundRemoval()
        } catch {
            if !(error is CancellationError) {
                self.error = NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试")
            }
            throw error
        }
    }

    /// 删除所有导入文件；在线或关闭字幕的明确选择继续保留。
    func removeAllSubtitles() throws {
        try removeSubtitles(.all)
    }

    private enum RemovalScope: Sendable {
        case package(String)
        case assets(Set<String>)
        case entries(Set<String>)
        case all

        func includes(_ entry: SubtitleLibraryEntry) -> Bool {
            switch self {
            case .package(let id): return entry.packageID == id
            case .assets(let ids): return ids.contains(entry.assetID)
            case .entries(let ids): return ids.contains(entry.id)
            case .all: return true
            }
        }

        func removesEmptyProvenance(in snapshot: SubtitleLibrarySnapshot) -> Bool {
            switch self {
            case .package(let id): return snapshot.packages.contains { $0.id == id }
            case .all: return !snapshot.packages.isEmpty || !snapshot.groups.isEmpty
            case .assets, .entries: return false
            }
        }
    }

    private func removeSubtitles(_ scope: RemovalScope) throws {
        try ensureCanRemove()
        do {
            guard let removal = try Self.removing(scope, from: snapshot) else { return }
            try commit(removal.snapshot)
            didRemoveAssets(removal.removedAssetIDs)
            NeiroLogger(category: "Subtitle").info("已移除字幕条目 (\(removal.removedAssetIDs.count) 个资源)")
        } catch {
            if !(error is CancellationError) {
                self.error = NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试")
            }
            throw error
        }
        do {
            if let reclaimAssets { try reclaimAssets(directory, snapshot) }
            else { try SubtitleImportService.removeOrphanAssets(directory: directory, snapshot: snapshot) }
        } catch {
            self.error = "字幕记录已移除，未引用的字幕文件尚未回收：\(NetworkErrorText.message(for: error, fallback: "本地文件操作失败，请重试"))"
        }
    }

    private func ensureCanRemove() throws {
        try ensureWritable()
        guard !isLoading else { throw SubtitleLibraryError.unavailable("请先完成或取消正在进行的导入，再删除字幕。") }
        guard !isRemoving else { throw SubtitleLibraryError.unavailable("已有字幕删除任务正在进行。") }
        try Task.checkCancellation()
    }

    nonisolated private static func removing(_ scope: RemovalScope, from snapshot: SubtitleLibrarySnapshot) throws
        -> (snapshot: SubtitleLibrarySnapshot, removedAssetIDs: Set<String>)? {
        try Task.checkCancellation()
        var next = snapshot
        next.entries.removeAll { scope.includes($0) }
        guard next.entries.count != snapshot.entries.count || scope.removesEmptyProvenance(in: next) else { return nil }
        let liveGroups = Set(next.entries.map(\.groupID))
        let livePackages = Set(next.entries.map(\.packageID))
        let liveAssets = Set(next.entries.map(\.assetID))
        next.groups.removeAll { !liveGroups.contains($0.id) }
        next.packages.removeAll { !livePackages.contains($0.id) }
        next.assets.removeAll { !liveAssets.contains($0.id) }
        Self.pruneBindings(in: &next)
        try Task.checkCancellation()
        return (next, Set(snapshot.assets.map(\.id)).subtracting(liveAssets))
    }

    private func didRemoveAssets(_ ids: Set<String>) {
        for id in ids {
            // 删除前启动的解码不能改写之后重新导入的同一内容。
            encodingGenerations[id] = (encodingGenerations[id] ?? 0) &+ 1
        }
        lastImportReport = nil
        pendingImportNoticeID = nil
    }

    private func reclaimAfterBackgroundRemoval() async {
        let directory = self.directory
        let committed = snapshot
        do {
            // 即使页面已离开，已提交的删除仍需完成资产清理。
            if let reclaimAssets { try reclaimAssets(directory, committed) }
            else {
                try await Task.detached(priority: .utility) {
                    try SubtitleImportService.removeOrphanAssets(directory: directory, snapshot: committed)
                }.value
            }
        } catch {
            self.error = "字幕记录已移除，未引用的字幕文件尚未回收：\(NetworkErrorText.message(for: error, fallback: "本地文件操作失败，请重试"))"
        }
    }

    nonisolated private static func merge(_ prepared: SubtitlePreparedImport, into current: SubtitleLibrarySnapshot)
        -> (snapshot: SubtitleLibrarySnapshot, report: SubtitleImportReport) {
        var next = current
        let alreadyImported = next.packages.contains { $0.id == prepared.package.id }
        let existingAssetIDs = Set(next.assets.map(\.id))
        let newAssets = prepared.assets.filter { !existingAssetIDs.contains($0.asset.id) }
        let existingGroupIDs = Set(next.groups.map(\.id))
        let existingEntryIDs = Set(next.entries.map(\.id))
        let newGroups = prepared.groups.filter { !existingGroupIDs.contains($0.id) }
        let newEntries = prepared.entries.filter { !existingEntryIDs.contains($0.id) }
        next.assets.append(contentsOf: newAssets.map(\.asset))
        if !alreadyImported { next.packages.append(prepared.package) }
        next.groups.append(contentsOf: newGroups)
        next.entries.append(contentsOf: newEntries)
        Self.associateVerifiedGroups(in: &next)
        let synchronizedAssets = prepared.assets.reduce(into: 0) { count, item in
            if item.asset.isSynchronized { count += 1 }
        }
        var report = SubtitleImportReport(packageID: prepared.package.id, fileName: prepared.package.fileName,
            addedAssets: newAssets.count, reusedAssets: prepared.assets.count - newAssets.count,
            addedEntries: newEntries.count, workGroups: prepared.groups.count,
            synchronizedAssets: synchronizedAssets, reviewAssets: prepared.assets.count - synchronizedAssets,
            wasAlreadyImported: alreadyImported, diagnostics: prepared.package.diagnostics,
            repairedAssets: prepared.repairedAssets, wasPartial: prepared.wasPartial)
        return (next, report)
    }

    private func commitPreparedSliceOffMain(_ prepared: SubtitlePreparedImport,
                                            mergePackageDiagnostics: Bool = false) async throws -> SubtitleImportReport {
        while true {
            let baseRevision = revision
            let current = snapshot
            let respectCancellation = !prepared.wasPartial
            let task = Task.detached(priority: .utility) {
                if respectCancellation { try Task.checkCancellation() }
                return try Self.prepareSliceIndex(prepared, into: current, after: baseRevision,
                                                  mergePackageDiagnostics: mergePackageDiagnostics,
                                                  respectCancellation: respectCancellation)
            }
            let result = try await withTaskCancellationHandler(
                operation: { try await task.value },
                onCancel: { if respectCancellation { task.cancel() } }
            )
            if respectCancellation { try Task.checkCancellation() }
            try ensureWritable()
            // 手动选择或后台匹配可能并发推进 revision，发布前核对基线版本避免覆盖并发修改。
            guard revision == baseRevision else { continue }
            try publish(result.index)
            return result.report
        }
    }

    nonisolated private static func prepareSliceIndex(_ prepared: SubtitlePreparedImport,
                                                      into current: SubtitleLibrarySnapshot,
                                                      after revision: UInt64,
                                                      mergePackageDiagnostics: Bool,
                                                      respectCancellation: Bool) throws
        -> (index: PreparedIndex, report: SubtitleImportReport) {
        var next = current
        let alreadyIndex = next.packages.firstIndex { $0.id == prepared.package.id }
        let merged = Self.merge(prepared, into: next)
        next = merged.snapshot
        if mergePackageDiagnostics, let idx = alreadyIndex, !prepared.package.diagnostics.isEmpty {
            next.packages[idx].diagnostics.append(contentsOf: prepared.package.diagnostics)
        }
        let encoded = try Self.encode(next, after: revision, prepareBrowse: true,
                                      validation: .commit, respectCancellation: respectCancellation)
        return (encoded, merged.report)
    }

    private func localResolution(id: String, candidates: [SubtitleMatchCandidate], selection: SubtitleSelection,
                                  offset: Double) -> SubtitleResolvedSelection {
        do {
            let source = try assetSource(id: id)
            let asset = asset(forID: id)
            // 可播放字幕的提示交给正文页展示，提示本身不等于解析失败。
            let issue = asset?.isSynchronized == true ? nil : asset?.parseIssue
            return SubtitleResolvedSelection(source: source, diagnostic: issue, candidates: candidates, offset: offset,
                status: issue == nil ? .ready : .parseFailed, revision: revision,
                ruleVersion: SubtitleMatching.ruleVersion, selection: selection)
        } catch {
            return SubtitleResolvedSelection(source: nil,
                diagnostic: NetworkErrorText.message(for: error, fallback: "本地文件操作失败，请重试"), candidates: candidates,
                offset: offset, status: .missingAsset, revision: revision,
                ruleVersion: SubtitleMatching.ruleVersion, selection: selection)
        }
    }

    private func asset(forID id: String) -> SubtitleLibraryAsset? {
        if let latestMatchIndex, latestMatchIndex.revision == revision {
            return latestMatchIndex.value.assetsByID[id]
        }
        if let latestAssetsByID, latestAssetsByID.revision == revision {
            return latestAssetsByID.values[id]
        }
        let values = Dictionary(snapshot.assets.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        latestAssetsByID = (revision, values)
        return values[id]
    }

    private func matchLookupIndex() -> SubtitleMatchLookupIndex {
        if let latestMatchIndex, latestMatchIndex.revision == revision { return latestMatchIndex.value }
        let value = SubtitleMatchLookupIndex(snapshot: snapshot)
        latestMatchIndex = (revision, value)
        return value
    }

    private func matchingCandidates(for context: SubtitleTrackContext) -> SubtitleMatchResolution {
        let key = context.stableKey
        if let latestMatch, latestMatch.key == key, latestMatch.revision == revision { return latestMatch.value }
        let value = SubtitleMatching.resolve(context: context, snapshot: snapshot, lookup: matchLookupIndex())
        latestMatch = (key, revision, value)
        return value
    }

    private func remoteSource(_ value: String?, encoding: SubtitleTextEncoding) -> SubtitleSource? {
        guard let value, let url = URL(string: value) else { return nil }
        if url.isFileURL {
            let worksRoot = localWorksDirectoryOverride ?? LocalAudioLibraryStore.shared.worksDirectoryURL
            guard let resolvedURL = LocalAudioPathResolver.resolveAllowedWorksFileURL(url, extraRoot: worksRoot) else {
                return nil
            }
            return .remote(resolvedURL.absoluteString, encoding: encoding)
        }
        guard let scheme = url.scheme?.lowercased(),
              ["https", "http"].contains(scheme), url.host != nil else { return nil }
        return .remote(value, encoding: encoding)
    }

    private func mutate(_ change: (inout SubtitleLibrarySnapshot) throws -> Bool) throws {
        try ensureWritable()
        do {
            var next = snapshot
            guard try change(&next) else { return }
            try commit(next, validation: .commit)
        } catch {
            self.error = NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试")
            throw error
        }
    }

    private func ensureWritable() throws {
        if isHydrating { throw SubtitleLibraryError.unavailable("字幕索引正在加载，请稍候再试。") }
        if let storageFailure { throw SubtitleLibraryError.unavailable(storageFailure) }
    }

    private func commit(_ candidate: SubtitleLibrarySnapshot, validation: ValidationLevel = .full) throws {
        try publish(Self.encode(candidate, after: revision, validation: validation))
    }

    private struct PreparedIndex: Sendable {
        let snapshot: SubtitleLibrarySnapshot
        let data: Data
        let browseProjection: SubtitleLibraryBrowseProjection?
        let matchIndex: SubtitleMatchLookupIndex?
    }

    private func publish(_ encoded: PreparedIndex) throws {
        try SubtitleImportService.ensureDiskSpace(in: directory, additionalBytes: Int64(encoded.data.count))
        try writeIndex(encoded.data, directory.appendingPathComponent("Index/library.json"))
        latestBrowseProjection = encoded.browseProjection.map { (encoded.snapshot.revision, $0) }
        latestMatchIndex = encoded.matchIndex.map { (encoded.snapshot.revision, $0) }
        latestAssetsByID = nil
        snapshot = encoded.snapshot
        error = nil
    }

    /// 索引校验分级：full 校验全部不变量；commit 供高频匹配检查点使用，
    /// 跳过逐条目的 stableID SHA256 重算（条目集合未被该路径触碰），其余引用与路径检查保留。
    enum ValidationLevel: Sendable {
        case full, commit
    }

    nonisolated private static func decodeIndexData(_ rawData: Data) throws -> Data {
        guard rawData.starts(with: compressedIndexMagic) else { return rawData }
        let payload = Data(rawData.dropFirst(compressedIndexMagic.count))
        let decoded = try (payload as NSData).decompressed(using: .lzfse) as Data
        guard decoded.count <= maximumDecodedIndexBytes else {
            throw SubtitleLibraryError.invalid("字幕索引超过可读取大小，原数据已保留。")
        }
        return decoded
    }

    nonisolated private static func encode(_ candidate: SubtitleLibrarySnapshot, after revision: UInt64,
                                          prepareBrowse: Bool = false,
                                          validation: ValidationLevel = .full,
                                          respectCancellation: Bool = true) throws -> PreparedIndex {
        if respectCancellation { try Task.checkCancellation() }
        var next = candidate
        guard revision < UInt64.max else { throw SubtitleLibraryError.invalid("字幕库版本计数已超出范围。") }
        next.revision = revision + 1
        try Self.validate(next, level: validation)
        let data: Data = try autoreleasepool {
            let encoder = JSONEncoder()
            let jsonData = try encoder.encode(next)
            guard jsonData.count <= Self.maximumDecodedIndexBytes else {
                throw SubtitleLibraryError.invalid("字幕索引超过可保存大小。")
            }
            let compressed = try (jsonData as NSData).compressed(using: .lzfse) as Data
            var packaged = Data()
            packaged.reserveCapacity(compressedIndexMagic.count + compressed.count)
            packaged.append(compressedIndexMagic)
            packaged.append(compressed)
            guard packaged.count <= Self.maximumIndexBytes else {
                throw SubtitleLibraryError.invalid("字幕索引超过可保存大小。")
            }
            return packaged
        }
        if respectCancellation { try Task.checkCancellation() }
        let projection = prepareBrowse ? SubtitleLibraryBrowseProjection(snapshot: next) : nil
        let matchIndex = prepareBrowse ? SubtitleMatchLookupIndex(snapshot: next) : nil
        if respectCancellation { try Task.checkCancellation() }
        return PreparedIndex(snapshot: next, data: data, browseProjection: projection, matchIndex: matchIndex)
    }

    nonisolated private static func prepareOffMain<Value: Sendable>(before: (@Sendable () async -> Void)?,
        _ prepare: @escaping @Sendable () throws -> Value) async throws -> Value {
        let task = Task.detached(priority: .utility) {
            if let before { await before() }
            try Task.checkCancellation()
            return try prepare()
        }
        return try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
    }

    private static func bindingIndex(for context: SubtitleTrackContext, in snapshot: inout SubtitleLibrarySnapshot) -> Int {
        if let index = snapshot.bindings.firstIndex(where: { $0.id == context.stableKey }) { return index }
        snapshot.bindings.append(SubtitleTrackBinding(context: context, selection: .automatic))
        return snapshot.bindings.count - 1
    }

    nonisolated private static func mergeVerifiedWorks(_ works: [SubtitleWorkReference], into snapshot: inout SubtitleLibrarySnapshot) throws -> Bool {
        if works.count == 1, let work = works.first, snapshot.verifiedWorks.contains(work) { return false }
        var positions = Dictionary(uniqueKeysWithValues: snapshot.verifiedWorks.enumerated().map { ($0.element.identityKey, $0.offset) })
        var changed = false
        for work in works {
            try validateWork(work)
            let key = work.identityKey
            if let index = positions[key] {
                guard snapshot.verifiedWorks[index] != work else { continue }
                snapshot.verifiedWorks[index] = work
            } else {
                positions[key] = snapshot.verifiedWorks.count
                snapshot.verifiedWorks.append(work)
            }
            changed = true
        }
        guard changed else { return false }
        associateVerifiedGroups(in: &snapshot)
        pruneBindings(in: &snapshot)
        return true
    }

    nonisolated private static func associateVerifiedGroups(in snapshot: inout SubtitleLibrarySnapshot) {
        let worksByRJ = Dictionary(grouping: snapshot.verifiedWorks.compactMap { work in
            SubtitleRJ.normalized(work.sourceID).map { (sourceID: $0, work: work) }
        }, by: { $0.sourceID })
        for index in snapshot.groups.indices {
            let group = snapshot.groups[index]
            guard !group.isManuallyAssociated, group.recognitionIssue == nil, let source = group.detectedSourceID else { continue }
            let works = worksByRJ[source] ?? []
            snapshot.groups[index].resolvedWork = works.count == 1 ? works.first?.work : nil
            snapshot.groups[index].associationIssue = works.count > 1
                ? "多个真实作品记录使用相同 RJ，请手动确认目录服务和作品版本。" : nil
            if works.count == 1 { snapshot.groups[index].lookupMissed = false }
        }
    }

    nonisolated private static func hasContribution(assetID: String, for context: SubtitleTrackContext, in snapshot: SubtitleLibrarySnapshot) -> Bool {
        let groups = Set(snapshot.groups.filter {
            $0.resolvedWork?.catalogueID == context.catalogueID && $0.resolvedWork?.workID == context.workID
        }.map(\.id))
        return snapshot.entries.contains { $0.assetID == assetID && groups.contains($0.groupID) }
    }

    nonisolated private static func contributionKeys(in snapshot: SubtitleLibrarySnapshot) -> Set<String> {
        let worksByGroup = Dictionary(uniqueKeysWithValues: snapshot.groups.compactMap { group in
            group.resolvedWork.map { (group.id, $0.identityKey) }
        })
        return Set(snapshot.entries.compactMap { entry in
            worksByGroup[entry.groupID].map { $0 + ":" + entry.assetID }
        })
    }

    nonisolated private static func contributionKey(assetID: String, context: SubtitleTrackContext) -> String {
        SubtitleContentHash.identity([context.catalogueID, String(context.workID)]) + ":" + assetID
    }

    nonisolated private static func pruneBindings(in snapshot: inout SubtitleLibrarySnapshot) {
        guard !snapshot.bindings.isEmpty else { return }
        let contributions = contributionKeys(in: snapshot)
        let validAssetIDs = Set(snapshot.assets.map(\.id))
        let bindings = snapshot.bindings.filter { binding in
            if case .asset(let id) = binding.selection {
                if binding.isDirectAsset {
                    return validAssetIDs.contains(id)
                }
                return contributions.contains(contributionKey(assetID: id, context: binding.context))
            }
            return true
        }
        snapshot.bindings = bindings
    }

    nonisolated private static func validate(_ snapshot: SubtitleLibrarySnapshot,
                                             level: ValidationLevel = .full) throws {
        guard snapshot.schemaVersion == 1 else {
            throw SubtitleLibraryError.invalid("暂不支持字幕索引版本 \(snapshot.schemaVersion)。")
        }
        for (ids, label) in [(snapshot.packages.map(\.id), "来源包"), (snapshot.assets.map(\.id), "资产"),
                              (snapshot.groups.map(\.id), "作品组"), (snapshot.entries.map(\.id), "来源条目"),
                              (snapshot.bindings.map(\.id), "音轨绑定"), (snapshot.verifiedWorks.map(\.identityKey), "已核验作品")] {
            guard Set(ids).count == ids.count else { throw SubtitleLibraryError.invalid("字幕索引存在重复\(label)。") }
        }
        let packageIDs = Set(snapshot.packages.map(\.id))
        let assetIDs = Set(snapshot.assets.map(\.id))
        let groups = Dictionary(uniqueKeysWithValues: snapshot.groups.map { ($0.id, $0) })
        for package in snapshot.packages {
            guard SubtitleContentHash.isValid(package.id), !package.fileName.isEmpty, package.byteCount > 0,
                  package.importedAt.timeIntervalSince1970.isFinite,
                  package.contentHash.map(SubtitleContentHash.isValid) ?? true else {
                throw SubtitleLibraryError.invalid("字幕来源包记录无效。")
            }
        }
        var assetByteCount: Int64 = 0
        for asset in snapshot.assets {
            try SubtitleImportService.validateAssetPath(asset)
            let (sum, overflow) = assetByteCount.addingReportingOverflow(asset.byteCount)
            guard !overflow else { throw SubtitleLibraryError.invalid("字幕资产总大小超出有效范围，原索引已保留。") }
            assetByteCount = sum
        }
        for group in snapshot.groups {
            guard SubtitleContentHash.isValid(group.id), packageIDs.contains(group.packageID),
                  SubtitleImportService.isSafeRelativePath(group.scopePath, allowEmpty: true),
                  group.detectedSourceID == nil || SubtitleRJ.normalized(group.detectedSourceID) == group.detectedSourceID else {
                throw SubtitleLibraryError.invalid("字幕作品组记录无效。")
            }
            if let work = group.resolvedWork { try validateWork(work) }
        }
        for entry in snapshot.entries {
            try autoreleasepool {
                guard packageIDs.contains(entry.packageID),
                      groups[entry.groupID]?.packageID == entry.packageID, assetIDs.contains(entry.assetID),
                      SubtitleImportService.isSafeRelativePath(entry.originalPath),
                      SubtitleImportService.isSafeRelativePath(entry.relativeTrackPath) else {
                    throw SubtitleLibraryError.invalid("字幕条目身份、引用或路径无效。")
                }
                // commit 级检查跳过未变化条目的 stableID 哈希重算。
                guard level == .commit
                      || entry.id == SubtitleLibraryEntry.stableID(packageID: entry.packageID,
                          originalPath: entry.originalPath, occurrence: entry.occurrence) else {
                    throw SubtitleLibraryError.invalid("字幕条目身份、引用或路径无效。")
                }
            }
        }
        guard Set(snapshot.entries.map(\.assetID)) == assetIDs else {
            throw SubtitleLibraryError.invalid("字幕索引存在没有有效来源的资产。")
        }
        let contributions = snapshot.bindings.isEmpty ? [] : contributionKeys(in: snapshot)
        for binding in snapshot.bindings {
            try validateContext(binding.context)
            guard binding.offset.isFinite else { throw SubtitleLibraryError.invalid("字幕偏移值无效。") }
            if case .asset(let id) = binding.selection {
                let validContribution = contributions.contains(contributionKey(assetID: id, context: binding.context))
                let validDirectAsset = binding.isDirectAsset && assetIDs.contains(id)
                guard validContribution || validDirectAsset else {
                    throw SubtitleLibraryError.invalid("字幕手动绑定没有对应作品的有效来源。")
                }
            }
        }
        for work in snapshot.verifiedWorks { try validateWork(work) }
    }

    nonisolated private static func validateWork(_ work: SubtitleWorkReference) throws {
        let catalogue = work.catalogueID.trimmingCharacters(in: .whitespacesAndNewlines)
        let validNegativeLocal = work.workID < 0 && (catalogue == "local" || catalogue == "asmr.one")
        guard (work.workID > 0 || validNegativeLocal),
              !catalogue.isEmpty,
              catalogue.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw SubtitleLibraryError.invalid("作品缺少有效的目录服务身份或真实 API ID。")
        }
    }

    nonisolated private static func validateContext(_ context: SubtitleTrackContext) throws {
        try validateWork(SubtitleWorkReference(catalogueID: context.catalogueID, workID: context.workID,
                                              sourceID: context.sourceID, title: ""))
        guard !context.relativePath.isEmpty, context.relativePath.allSatisfy({
            !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("/") && !$0.contains("\\")
                && $0.rangeOfCharacter(from: .controlCharacters) == nil
        }), context.duration.map({ $0.isFinite && $0 >= 0 }) ?? true,
              context.scopeDisambiguator.map({ !$0.isEmpty && $0.rangeOfCharacter(from: .controlCharacters) == nil }) ?? true else {
            throw SubtitleLibraryError.invalid("音轨缺少有效原始路径或时长。")
        }
    }
}

/// 合并导入进度回调，减少主线程刷新次数。
private final class SubtitleImportProgressRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var latest: SubtitleArchiveProgress?
    private var pending = false
    private var finished = false
    private var lastDelivery = -Double.infinity

    func offer(_ progress: SubtitleArchiveProgress) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { return false }
        latest = progress
        guard !pending, ProcessInfo.processInfo.systemUptime - lastDelivery >= 0.1 else { return false }
        pending = true
        return true
    }

    func take() -> SubtitleArchiveProgress? {
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { return nil }
        pending = false
        lastDelivery = ProcessInfo.processInfo.systemUptime
        defer { latest = nil }
        return latest
    }

    func finish() {
        lock.lock()
        defer { lock.unlock() }
        finished = true
        latest = nil
    }
}

private final class StreamingImportAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var hasCommittedSlices = false
    private var addedAssets = 0
    private var reusedAssets = 0
    private var addedEntries = 0
    private var repairedAssets = 0
    private var groupIDs: Set<String> = []
    private var syncAssetIDs: Set<String> = []
    private var allAssetIDs: Set<String> = []
    private var diagnostics: [SubtitleImportDiagnostic] = []
    private var lastEntryIDs: Set<String> = []
    private var wasAlreadyImportedAtStart: Bool

    init(wasAlreadyImportedAtStart: Bool) {
        self.wasAlreadyImportedAtStart = wasAlreadyImportedAtStart
    }

    func record(_ report: SubtitleImportReport,
                workGroups: [String],
                assetIDs: [String],
                synchronizedAssetIDs: [String],
                diagnostics: [SubtitleImportDiagnostic]) {
        lock.lock()
        defer { lock.unlock() }
        if !hasCommittedSlices {
            wasAlreadyImportedAtStart = report.wasAlreadyImported
        }
        hasCommittedSlices = true
        addedAssets += report.addedAssets
        reusedAssets += report.reusedAssets
        addedEntries += report.addedEntries
        repairedAssets = max(repairedAssets, report.repairedAssets)
        groupIDs.formUnion(workGroups)
        syncAssetIDs.formUnion(synchronizedAssetIDs)
        allAssetIDs.formUnion(assetIDs)
        self.diagnostics.append(contentsOf: diagnostics)
    }

    func buildFinalReport(packageID: String, fileName: String, wasPartial: Bool) -> SubtitleImportReport {
        lock.lock()
        defer { lock.unlock() }
        let totalAssets = max(allAssetIDs.count, addedAssets + reusedAssets)
        return SubtitleImportReport(
            packageID: packageID,
            fileName: fileName,
            addedAssets: addedAssets,
            reusedAssets: reusedAssets,
            addedEntries: addedEntries,
            workGroups: groupIDs.count,
            synchronizedAssets: syncAssetIDs.count,
            reviewAssets: max(0, totalAssets - syncAssetIDs.count),
            wasAlreadyImported: wasAlreadyImportedAtStart,
            diagnostics: diagnostics,
            repairedAssets: repairedAssets,
            wasPartial: wasPartial
        )
    }
}
