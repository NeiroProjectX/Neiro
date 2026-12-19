import Foundation
import CryptoKit

struct SubtitlePreparedAsset: Sendable {
    let asset: SubtitleLibraryAsset
    let stagedURL: URL
}

struct SubtitlePreparedImport: Sendable {
    let package: SubtitleImportPackage
    let groups: [SubtitleWorkGroup]
    let entries: [SubtitleLibraryEntry]
    let assets: [SubtitlePreparedAsset]
    let repairedAssets: Int
    var wasPartial: Bool = false
}

/// 清单只记录未完成的导入；完成后的唯一依据是正式索引。
struct SubtitleImportManifest: Codable, Sendable {
    enum Phase: String, Codable, Sendable {
        case selected, staging, inspected, assetsPrepared, indexCommitted
    }

    let importID: String
    var phase: Phase
    var packageID: String?
    var assets: [SubtitleLibraryAsset] = []
    var committedRevision: UInt64?
}

struct SubtitleImportService: Sendable {
    typealias Extractor = @Sendable (URL, URL, String, (@Sendable (SubtitleArchiveProgress) -> Void)?) async throws -> SubtitleArchiveExtraction
    private let extractor: Extractor
    private let usesNativeReader: Bool

    init() {
        self.usesNativeReader = true
        self.extractor = { archive, destination, originalFileName, progress in
            try await SubtitleArchiveReader.extract(archiveURL: archive, destination: destination,
                                                    originalFileName: originalFileName, progress: progress)
        }
    }

    init(extractor: @escaping Extractor) {
        self.usesNativeReader = false
        self.extractor = extractor
    }

    /// 在独立任务中执行复制、哈希、并发解码与可选分批流式落库，避免阻塞播放界面。
    func prepare(archiveURL: URL, libraryDirectory: URL, importID: String,
                 existingAssets: [SubtitleLibraryAsset],
                 preservePartialOnCancel: Bool = false,
                 onBatch: (@Sendable (SubtitlePreparedImport) async throws -> Void)? = nil,
                 progress: (@Sendable (SubtitleArchiveProgress) -> Void)? = nil) async throws -> SubtitlePreparedImport {
        guard archiveURL.isFileURL else { throw SubtitleLibraryError.invalid("请选择本机或文件提供器中的压缩文件。") }
        let taskDirectory = try Self.taskDirectory(importID: importID, in: libraryDirectory)
        try FileManager.default.createDirectory(at: taskDirectory, withIntermediateDirectories: true)
        var manifest = SubtitleImportManifest(importID: importID, phase: .selected)
        try Self.writeManifest(manifest, in: taskDirectory)
        let stagingURL = taskDirectory.appendingPathComponent("archive.input")
        manifest.phase = .staging
        try Self.writeManifest(manifest, in: taskDirectory)
        let copied = try await Self.copyArchive(archiveURL, to: stagingURL)
        let packageID = SubtitleContentHash.identity([copied.hash] + SubtitleGrouping.packageScopeIdentity(archiveURL.lastPathComponent))
        manifest.packageID = packageID
        try Self.writeManifest(manifest, in: taskDirectory)
        try Task.checkCancellation()

        let extractionDirectory = taskDirectory.appendingPathComponent("Extracted", isDirectory: true)
        let extraction: SubtitleArchiveExtraction
        if usesNativeReader {
            extraction = try await SubtitleArchiveReader.extract(
                archiveURL: stagingURL,
                destination: extractionDirectory,
                originalFileName: archiveURL.lastPathComponent,
                preserveOnCancel: preservePartialOnCancel,
                progress: progress
            )
        } else {
            extraction = try await extractor(stagingURL, extractionDirectory, archiveURL.lastPathComponent, progress)
        }

        let initialByID = Dictionary(uniqueKeysWithValues: existingAssets.map { ($0.id, $0) })
        var knownAssetsByID = initialByID
        var diagnostics = extraction.diagnostics
        let canonicalRoot = extractionDirectory.standardizedFileURL.resolvingSymlinksInPath().path + "/"
        var seenEntryIDs = Set<String>()
        var occurrencesByPath: [String: Set<UInt32>] = [:]
        var verifiedParents = Set<String>()
        var sanitizedPaths = 0

        struct ValidatedEntry: Sendable {
            let fileURL: URL
            let rawPath: String
            let displayPath: String
            let entryID: String
            let occurrence: UInt32
            let grouping: SubtitleEntryGrouping
            let groupID: String
        }

        var validated: [ValidatedEntry] = []
        validated.reserveCapacity(extraction.entries.count)
        for entry in extraction.entries {
            if !preservePartialOnCancel { try Task.checkCancellation() }
            try autoreleasepool {
                var displayPath = entry.relativePath
                if !Self.isSafeRelativePath(displayPath) {
                    guard let sanitized = Self.sanitizedRelativePath(displayPath) else {
                        diagnostics.append(.init(path: String(displayPath.prefix(120)),
                                                 message: "字幕文件名无法解析为有效编码，已跳过该文件。"))
                        return
                    }
                    displayPath = sanitized
                    sanitizedPaths += 1
                }
                try Self.validateEntry(entry, logicalPath: displayPath, beneath: canonicalRoot, verifiedParents: &verifiedParents)
                let sourceID = SubtitleLibraryEntry.stableID(packageID: packageID,
                    originalPath: entry.relativePath, occurrence: entry.occurrence)
                guard seenEntryIDs.insert(sourceID).inserted else {
                    throw SubtitleLibraryError.invalid("归档读取器返回了重复的字幕来源身份：\(displayPath)")
                }
                var occurrence = entry.occurrence
                while occurrencesByPath[displayPath, default: []].contains(occurrence) {
                    guard occurrence < UInt32.max else { throw SubtitleLibraryError.invalid("字幕重名数量超出范围。") }
                    occurrence += 1
                }
                occurrencesByPath[displayPath, default: []].insert(occurrence)
                let entryID = (displayPath == entry.relativePath && occurrence == entry.occurrence)
                    ? sourceID
                    : SubtitleLibraryEntry.stableID(packageID: packageID,
                                                    originalPath: displayPath, occurrence: occurrence)
                let grouping = SubtitleGrouping.group(path: displayPath, packageName: archiveURL.lastPathComponent)
                let groupID = SubtitleContentHash.identity([packageID, grouping.scopePath,
                                                            grouping.sourceID ?? "", grouping.issue ?? ""])
                validated.append(ValidatedEntry(
                    fileURL: entry.fileURL,
                    rawPath: entry.relativePath,
                    displayPath: displayPath,
                    entryID: entryID,
                    occurrence: occurrence,
                    grouping: grouping,
                    groupID: groupID
                ))
            }
        }
        if sanitizedPaths > 0 {
            diagnostics.append(.init(path: archiveURL.lastPathComponent,
                message: String(format: NeiroLocalization.string("%lld 个字幕文件名含无法解析的编码，已自动规整后导入。"),
                                sanitizedPaths)))
        }
        if validated.isEmpty {
            if extraction.wasCancelled { throw CancellationError() }
            let detail = diagnostics.prefix(3).map { "\($0.path)：\($0.message)" }.joined(separator: "\n")
            throw SubtitleLibraryError.invalid("压缩包中没有可保存的 LRC、SRT、VTT 或 TXT 字幕。" + (detail.isEmpty ? "" : "\n" + detail))
        }

        struct DecodedItem: Sendable {
            let index: Int
            let asset: SubtitleLibraryAsset?
            let stagedURL: URL?
            let byteCount: Int64
            let parseDiagnostic: String?
            let skippedEmpty: Bool
        }

        let baseWorkerCount = max(2, min(ProcessInfo.processInfo.activeProcessorCount, 3))
        let totalEntries = validated.count
        let initialSliceSize = (onBatch != nil && totalEntries >= 1_500) ? 1_500 : totalEntries
        let subsequentSliceSize = onBatch != nil ? min(12_000, max(1_500, totalEntries / 12)) : totalEntries
        var processedCount = 0
        var processedBytes: Int64 = 0
        var totalRepaired = 0
        var totalCommittedEntries = 0
        var lastCommittedImport: SubtitlePreparedImport?
        // 若用户在解包阶段停止但已有已解包条目，需完整落库已提取条目，不再被当前任务的取消标记提前打断。
        let drainExtractedOnCancel = extraction.wasCancelled && preservePartialOnCancel
        var cancelledDuringProcessing = extraction.wasCancelled

        var sliceStart = 0
        while sliceStart < totalEntries {
            if !drainExtractedOnCancel {
                if Task.isCancelled && preservePartialOnCancel {
                    cancelledDuringProcessing = true
                    break
                }
                try Task.checkCancellation()
            }

            let sliceLimit = sliceStart == 0 ? initialSliceSize : subsequentSliceSize
            let sliceEnd = min(totalEntries, sliceStart + sliceLimit)
            let slice = Array(validated[sliceStart..<sliceEnd])
            var batchAssets: [String: SubtitlePreparedAsset] = [:]
            var batchGroups: [String: SubtitleWorkGroup] = [:]
            var batchEntries: [SubtitleLibraryEntry] = []
            batchEntries.reserveCapacity(slice.count)
            var batchDiagnostics: [SubtitleImportDiagnostic] = sliceStart == 0 ? diagnostics : []

            // 在切片内以小分块（128 项）按系统热状态自适应并发哈希与解码，避免大包满载过热并支持取消后秒停。
            let subChunkSize = 128
            var offset = 0
            while offset < slice.count {
                if !drainExtractedOnCancel && Task.isCancelled {
                    cancelledDuringProcessing = true
                    break
                }
                let pacing = Self.processingPacing(baseWorkerCount: baseWorkerCount, totalEntries: totalEntries)
                let chunkOffset = offset
                let subEnd = min(slice.count, chunkOffset + subChunkSize)
                let subSlice = Array(slice[chunkOffset..<subEnd])
                let snapshotAssetsByID = knownAssetsByID

                let decodedChunk = try await withThrowingTaskGroup(of: [DecodedItem].self) { group in
                    let strideSize = max(1, (subSlice.count + pacing.workers - 1) / pacing.workers)
                    var workerOffset = 0
                    while workerOffset < subSlice.count {
                        let workerEnd = min(subSlice.count, workerOffset + strideSize)
                        let localStart = workerOffset
                        let localSlice = Array(subSlice[localStart..<workerEnd])
                        group.addTask {
                            var results: [DecodedItem] = []
                            results.reserveCapacity(localSlice.count)
                            for (localIdx, item) in localSlice.enumerated() {
                                let globalSliceIndex = chunkOffset + localStart + localIdx
                                let data = try Data(contentsOf: item.fileURL, options: .mappedIfSafe)
                                let bytes = Int64(data.count)
                                guard !data.isEmpty else {
                                    results.append(DecodedItem(index: globalSliceIndex, asset: nil, stagedURL: nil,
                                                               byteCount: 0, parseDiagnostic: nil, skippedEmpty: true))
                                    continue
                                }
                                let id = SubtitleContentHash.string(data)
                                // 已有相同内容资产时直接复用，跳过重复解码与耗时正则/排序。
                                if let existing = snapshotAssetsByID[id] {
                                    results.append(DecodedItem(index: globalSliceIndex, asset: existing, stagedURL: item.fileURL,
                                                               byteCount: bytes, parseDiagnostic: existing.parseIssue, skippedEmpty: false))
                                    continue
                                }
                                let format = (item.displayPath as NSString).pathExtension.lowercased()
                                var parsed = SubtitleLibraryAsset(id: id, relativeStoragePath: "Assets/\(id).\(format)",
                                                                 byteCount: bytes, format: format, isSynchronized: false)
                                var parseDiagnostic: String?
                                do {
                                    let document = try SubtitleTextDecoder.document(from: data, encoding: .automatic, fileExtension: format)
                                    if let detected = document.detectedEncoding {
                                        parsed.encoding = detected
                                    }
                                    parsed.isSynchronized = document.isSynchronized
                                    let issue = document.diagnostics.isEmpty ? nil : document.diagnostics.joined(separator: "\n")
                                    parsed.parseIssue = issue
                                    parsed.endingSeconds = document.endingSeconds
                                    parseDiagnostic = issue
                                } catch SubtitleTextDecodingError.emptyContent {
                                    results.append(DecodedItem(index: globalSliceIndex, asset: nil, stagedURL: nil,
                                                               byteCount: bytes, parseDiagnostic: "字幕没有可显示文本，未导入。", skippedEmpty: true))
                                    continue
                                } catch {
                                    let message = NetworkErrorText.message(for: error, fallback: "操作失败，请稍后重试")
                                    parsed.parseIssue = message
                                    parseDiagnostic = message
                                }
                                results.append(DecodedItem(index: globalSliceIndex, asset: parsed, stagedURL: item.fileURL,
                                                           byteCount: bytes, parseDiagnostic: parseDiagnostic, skippedEmpty: false))
                            }
                            return results
                        }
                        workerOffset = workerEnd
                    }

                    var combined: [DecodedItem] = []
                    combined.reserveCapacity(subSlice.count)
                    for try await part in group {
                        combined.append(contentsOf: part)
                    }
                    return combined.sorted { $0.index < $1.index }
                }

                for result in decodedChunk {
                    let item = slice[result.index]
                    processedBytes += result.byteCount
                    processedCount += 1
                    if result.skippedEmpty {
                        if let msg = result.parseDiagnostic {
                            batchDiagnostics.append(.init(path: item.displayPath, message: msg))
                        }
                        continue
                    }
                    guard let asset = result.asset, let stagedURL = result.stagedURL else { continue }
                    if let issue = result.parseDiagnostic {
                        batchDiagnostics.append(.init(path: item.displayPath, message: issue))
                    }
                    if batchAssets[asset.id] == nil {
                        batchAssets[asset.id] = SubtitlePreparedAsset(asset: asset, stagedURL: stagedURL)
                    }
                    knownAssetsByID[asset.id] = knownAssetsByID[asset.id] ?? asset
                    if batchGroups[item.groupID] == nil {
                        batchGroups[item.groupID] = SubtitleWorkGroup(
                            id: item.groupID,
                            packageID: packageID,
                            scopePath: item.grouping.scopePath,
                            detectedSourceID: item.grouping.sourceID,
                            recognitionIssue: item.grouping.issue,
                            resolvedWork: nil
                        )
                    }
                    batchEntries.append(SubtitleLibraryEntry(
                        id: item.entryID,
                        packageID: packageID,
                        groupID: item.groupID,
                        assetID: asset.id,
                        originalPath: item.displayPath,
                        relativeTrackPath: item.grouping.relativeTrackPath,
                        occurrence: item.occurrence
                    ))
                }

                if let lastItem = subSlice.last {
                    progress?(SubtitleArchiveProgress(
                        phase: .processing,
                        entriesProcessed: processedCount,
                        totalEntries: totalEntries,
                        decodedBytes: processedBytes,
                        currentPath: (lastItem.rawPath as NSString).lastPathComponent
                    ))
                }
                offset = subEnd
                if !drainExtractedOnCancel && Task.isCancelled && preservePartialOnCancel {
                    cancelledDuringProcessing = true
                    break
                }
                if offset < slice.count {
                    if pacing.coolDownNanoseconds > 0 {
                        try? await Task.sleep(nanoseconds: pacing.coolDownNanoseconds)
                    } else if totalEntries >= 3_000 {
                        await Task.yield()
                    }
                }
            }

            if !batchEntries.isEmpty {
                let preparedAssets = batchAssets.values.sorted { $0.asset.id < $1.asset.id }
                var nextManifestAssets = Set(manifest.assets.map(\.id))
                for item in preparedAssets where !nextManifestAssets.contains(item.asset.id) {
                    manifest.assets.append(knownAssetsByID[item.asset.id] ?? item.asset)
                    nextManifestAssets.insert(item.asset.id)
                }
                manifest.phase = .inspected
                try Self.writeManifest(manifest, in: taskDirectory)
                let repaired = try Self.installAssets(
                    preparedAssets,
                    existing: initialByID,
                    directory: libraryDirectory,
                    checkCancellation: !preservePartialOnCancel
                )
                totalRepaired += repaired
                manifest.phase = .assetsPrepared
                try Self.writeManifest(manifest, in: taskDirectory)

                let isPartial = cancelledDuringProcessing || sliceEnd < totalEntries
                let preparedSlice = SubtitlePreparedImport(
                    package: SubtitleImportPackage(
                        id: packageID,
                        fileName: archiveURL.lastPathComponent,
                        importedAt: Date(),
                        byteCount: copied.bytes,
                        diagnostics: batchDiagnostics,
                        contentHash: copied.hash
                    ),
                    groups: batchGroups.values.sorted { $0.id < $1.id },
                    entries: batchEntries,
                    assets: preparedAssets,
                    repairedAssets: totalRepaired,
                    wasPartial: isPartial
                )
                totalCommittedEntries += batchEntries.count

                if let onBatch, (sliceEnd < totalEntries || totalCommittedEntries > batchEntries.count || isPartial) {
                    try await onBatch(preparedSlice)
                    lastCommittedImport = preparedSlice
                } else {
                    lastCommittedImport = preparedSlice
                }
            }

            if cancelledDuringProcessing { break }
            sliceStart = sliceEnd
        }

        if cancelledDuringProcessing {
            guard preservePartialOnCancel, let partial = lastCommittedImport, totalCommittedEntries > 0 else {
                throw CancellationError()
            }
            return SubtitlePreparedImport(
                package: partial.package,
                groups: partial.groups,
                entries: partial.entries,
                assets: partial.assets,
                repairedAssets: totalRepaired,
                wasPartial: true
            )
        }

        guard let finalPrepared = lastCommittedImport, totalCommittedEntries > 0 else {
            let detail = diagnostics.prefix(3).map { "\($0.path)：\($0.message)" }.joined(separator: "\n")
            throw SubtitleLibraryError.invalid("压缩包中没有可保存的 LRC、SRT、VTT 或 TXT 字幕。" + (detail.isEmpty ? "" : "\n" + detail))
        }
        return finalPrepared
    }

    private static func processingPacing(baseWorkerCount: Int,
                                         totalEntries: Int) -> (workers: Int, coolDownNanoseconds: UInt64) {
        switch ProcessInfo.processInfo.thermalState {
        case .critical:
            return (1, 60_000_000)
        case .serious:
            return (1, 20_000_000)
        case .fair:
            return (min(baseWorkerCount, 2), totalEntries >= 3_000 ? 3_000_000 : 0)
        default:
            return (baseWorkerCount, 0)
        }
    }

    static func complete(importID: String, directory: URL, snapshot: SubtitleLibrarySnapshot) throws {
        let taskDirectory = try taskDirectory(importID: importID, in: directory)
        var manifest = try readManifest(in: taskDirectory)
        manifest.phase = .indexCommitted
        manifest.committedRevision = snapshot.revision
        try writeManifest(manifest, in: taskDirectory)
        try discardTask(directory: taskDirectory, manifest: manifest, retaining: Set(snapshot.assets.map(\.id)),
                        libraryDirectory: directory)
    }

    static func discard(importID: String, directory: URL, snapshot: SubtitleLibrarySnapshot) throws {
        let taskDirectory = try taskDirectory(importID: importID, in: directory)
        guard FileManager.default.fileExists(atPath: taskDirectory.path) else { return }
        let manifestURL = taskDirectory.appendingPathComponent("manifest.json")
        if !FileManager.default.fileExists(atPath: manifestURL.path) {
            // 清单尚未写入时不会安装资产，因此这里可安全删除整个任务目录。
            try FileManager.default.removeItem(at: taskDirectory)
            return
        }
        let manifest = try readManifest(in: taskDirectory)
        try discardTask(directory: taskDirectory, manifest: manifest, retaining: Set(snapshot.assets.map(\.id)),
                        libraryDirectory: directory)
    }

    /// 恢复只处理已有清单，不从文件反推新记录，也不清空其他暂存目录。
    static func recover(directory: URL, snapshot: SubtitleLibrarySnapshot) throws -> [String] {
        let imports = directory.appendingPathComponent("Imports", isDirectory: true)
        let children = try FileManager.default.contentsOfDirectory(at: imports,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [])
        var warnings: [String] = []
        for task in children {
            do {
                let values = try task.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard values.isDirectory == true, values.isSymbolicLink != true else {
                    throw SubtitleLibraryError.invalid("不是受管的导入目录。")
                }
                let manifest = try readManifest(in: task)
                guard manifest.importID == task.lastPathComponent else {
                    throw SubtitleLibraryError.invalid("导入清单与任务目录不一致。")
                }
                try discardTask(directory: task, manifest: manifest, retaining: Set(snapshot.assets.map(\.id)),
                                libraryDirectory: directory)
            } catch {
                warnings.append("导入暂存 \(task.lastPathComponent) 已保留：\(NetworkErrorText.message(for: error, fallback: "本地文件操作失败，请重试"))")
            }
        }
        if warnings.isEmpty { try removeOrphanAssets(directory: directory, snapshot: snapshot) }
        return warnings
    }

    /// 索引不可读时的保守清理：只回收 `Imports/*` 暂存目录，保留 `Assets/`。
    @discardableResult
    static func discardAllStaging(directory: URL) -> [String] {
        let imports = directory.appendingPathComponent("Imports", isDirectory: true)
        var warnings: [String] = []
        guard let children = try? FileManager.default.contentsOfDirectory(
            at: imports,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: []) else {
            return warnings
        }
        let fm = FileManager.default
        for task in children {
            do {
                let values = try task.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard values.isDirectory == true, values.isSymbolicLink != true else {
                    throw SubtitleLibraryError.invalid("不是受管的导入目录。")
                }
                try fm.removeItem(at: task)
            } catch {
                warnings.append("导入暂存 \(task.lastPathComponent) 已保留：\(NetworkErrorText.message(for: error, fallback: "本地文件操作失败，请重试"))")
            }
        }
        return warnings
    }

    static func removeOrphanAssets(directory: URL, snapshot: SubtitleLibrarySnapshot) throws {
        let root = directory.appendingPathComponent("Assets", isDirectory: true)
        let live = Set(snapshot.assets.map(\.relativeStoragePath))
        let files = try FileManager.default.contentsOfDirectory(at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey], options: [])
        for file in files {
            let name = file.lastPathComponent
            let id = file.deletingPathExtension().lastPathComponent
            guard SubtitleContentHash.isValid(id), ["lrc", "srt", "vtt", "txt"].contains(file.pathExtension),
                  !live.contains("Assets/" + name) else { continue }
            let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else { continue }
            try FileManager.default.removeItem(at: file)
        }
    }

    private static func copyArchive(_ source: URL, to destination: URL) async throws -> (hash: String, bytes: Int64) {
        // 取消可从任意线程发起；文件读取仍由导入任务统一管理。
        final class ReadCoordination: @unchecked Sendable {
            let coordinator = NSFileCoordinator(filePresenter: nil)
        }

        let securityScope = source.startAccessingSecurityScopedResource()
        defer { if securityScope { source.stopAccessingSecurityScopedResource() } }
        let coordination = ReadCoordination()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            var coordinationError: NSError?
            var copied: Result<(hash: String, bytes: Int64), Error>?
            coordination.coordinator.coordinate(readingItemAt: source, options: [], error: &coordinationError) { readableURL in
                copied = Result {
                    try Task.checkCancellation()
                    // 文件提供器可能在协调期间移动文件；应读取它实际授予的 URL。
                    let values = try readableURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                    guard values.isRegularFile == true else {
                        throw SubtitleLibraryError.invalid("所选文件不是普通压缩文件。")
                    }
                    if let size = values.fileSize, Int64(size) > SubtitleArchiveLimits.default.maximumInputBytes {
                        throw SubtitleLibraryError.invalid("所选压缩包超过导入大小上限。")
                    }
                    try Self.ensureDiskSpace(in: destination.deletingLastPathComponent(),
                                             additionalBytes: Int64(values.fileSize ?? 0))
                    // 同卷优先使用 APFS CoW 克隆（零字节复制），失败则回退到单遍流式拷贝。
                    if (try? FileManager.default.copyItem(at: readableURL, to: destination)) != nil {
                        return try Self.hashStagedArchive(at: destination)
                    }
                    guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
                        throw SubtitleLibraryError.unavailable("无法创建压缩包暂存文件。")
                    }
                    let input = try FileHandle(forReadingFrom: readableURL)
                    defer { try? input.close() }
                    let output = try FileHandle(forWritingTo: destination)
                    defer { try? output.close() }
                    var digest = SHA256()
                    var count: Int64 = 0
                    var nextSpaceCheck: Int64 = 0
                    while true {
                        try Task.checkCancellation()
                        let hasMore = try autoreleasepool {
                            guard let data = try input.read(upToCount: 1_048_576), !data.isEmpty else { return false }
                            count += Int64(data.count)
                            guard count <= SubtitleArchiveLimits.default.maximumInputBytes else {
                                throw SubtitleLibraryError.invalid("所选压缩包超过导入大小上限。")
                            }
                            if count >= nextSpaceCheck {
                                try Self.ensureDiskSpace(in: destination.deletingLastPathComponent(), additionalBytes: Int64(data.count))
                                nextSpaceCheck = count + 4_194_304
                            }
                            digest.update(data: data)
                            try output.write(contentsOf: data)
                            return true
                        }
                        if !hasMore { break }
                    }
                    try output.synchronize()
                    guard count > 0 else { throw SubtitleLibraryError.invalid("所选压缩包为空。") }
                    return (digest.finalize().map { String(format: "%02x", $0) }.joined(), count)
                }
            }
            try Task.checkCancellation()
            if let coordinationError { throw coordinationError }
            guard let copied else { throw SubtitleLibraryError.unavailable("文件提供器没有提供可读取的压缩文件。") }
            return try copied.get()
        } onCancel: {
            coordination.coordinator.cancel()
        }
    }

    private static func hashStagedArchive(at url: URL) throws -> (hash: String, bytes: Int64) {
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        var digest = SHA256()
        var count: Int64 = 0
        while true {
            try Task.checkCancellation()
            let hasMore = try autoreleasepool {
                guard let data = try input.read(upToCount: 1_048_576), !data.isEmpty else { return false }
                count += Int64(data.count)
                guard count <= SubtitleArchiveLimits.default.maximumInputBytes else {
                    throw SubtitleLibraryError.invalid("所选压缩包超过导入大小上限。")
                }
                digest.update(data: data)
                return true
            }
            if !hasMore { break }
        }
        guard count > 0 else { throw SubtitleLibraryError.invalid("所选压缩包为空。") }
        return (digest.finalize().map { String(format: "%02x", $0) }.joined(), count)
    }

    private static func installAssets(_ prepared: [SubtitlePreparedAsset],
                                      existing: [String: SubtitleLibraryAsset],
                                      directory: URL,
                                      checkCancellation: Bool = true) throws -> Int {
        var repaired = 0
        for item in prepared {
            if checkCancellation { try Task.checkCancellation() }
            let wasRepaired = try autoreleasepool {
                let asset = existing[item.asset.id] ?? item.asset
                try validateAssetPath(asset)
                let destination = directory.appendingPathComponent(asset.relativeStoragePath)
                if FileManager.default.fileExists(atPath: destination.path) {
                    let values = try destination.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                    guard values.isRegularFile == true, values.isSymbolicLink != true else {
                        throw SubtitleLibraryError.invalid("受管字幕位置被非普通文件占用：\(asset.id)")
                    }
                    if values.fileSize == Int(asset.byteCount) {
                        let bytes = try Data(contentsOf: destination, options: .mappedIfSafe)
                        if SubtitleContentHash.string(bytes) == asset.id { return false }
                    }
                    let stagedBytes = try Data(contentsOf: item.stagedURL, options: .mappedIfSafe)
                    guard SubtitleContentHash.string(stagedBytes) == asset.id else {
                        throw SubtitleLibraryError.invalid("暂存字幕在提交前发生改变：\(item.asset.id)")
                    }
                    _ = try FileManager.default.replaceItemAt(destination, withItemAt: item.stagedURL)
                    return existing[asset.id] != nil
                }
                // 新资产位于独占暂存目录，前序阶段刚完成哈希校验，直接同卷移动避免二次全量读盘。
                try FileManager.default.moveItem(at: item.stagedURL, to: destination)
                return existing[asset.id] != nil
            }
            if wasRepaired { repaired += 1 }
        }
        return repaired
    }

    static func ensureDiskSpace(in directory: URL, additionalBytes: Int64) throws {
        let attributes = try FileManager.default.attributesOfFileSystem(forPath: directory.path)
        guard let available = attributes[.systemFreeSize] as? NSNumber else {
            throw SubtitleLibraryError.unavailable("无法确认字幕暂存目录的可用空间。")
        }
        let (required, overflow) = additionalBytes.addingReportingOverflow(SubtitleArchiveLimits.default.minimumFreeDiskBytes)
        guard additionalBytes >= 0, !overflow, available.int64Value >= required else {
            throw SubtitleLibraryError.unavailable("设备可用空间不足，字幕导入已停止，原有字幕库保持不变。")
        }
    }

    private static func validateEntry(_ entry: SubtitleArchiveEntry,
                                      logicalPath: String,
                                      beneath canonicalRoot: String,
                                      verifiedParents: inout Set<String>) throws {
        guard isSafeRelativePath(logicalPath),
              entry.byteCount >= 0, entry.byteCount <= SubtitleArchiveLimits.default.maximumSubtitleBytes,
              ["lrc", "srt", "vtt", "txt"].contains((logicalPath as NSString).pathExtension.lowercased()) else {
            throw SubtitleLibraryError.invalid("归档读取器返回了无效字幕路径：\(entry.relativePath)")
        }
        // 同目录内大量条目复用已校验的父目录真实路径，随后立即校验条目本身非符号链接，减少重复系统调用。
        let parentURL = entry.fileURL.deletingLastPathComponent().standardizedFileURL
        let parentKey = parentURL.path
        if !verifiedParents.contains(parentKey) {
            let resolvedParent = parentURL.resolvingSymlinksInPath().path
            let canonicalParent = resolvedParent.hasSuffix("/") ? resolvedParent : resolvedParent + "/"
            guard canonicalParent.hasPrefix(canonicalRoot) else {
                throw SubtitleLibraryError.invalid("归档条目逃逸暂存目录：\(entry.relativePath)")
            }
            verifiedParents.insert(parentKey)
        }
        let values = try entry.fileURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              values.fileSize.map(Int64.init) == entry.byteCount else {
            throw SubtitleLibraryError.invalid("归档条目类型或长度不一致：\(entry.relativePath)")
        }
    }

    static func isSafeRelativePath(_ path: String, allowEmpty: Bool = false) -> Bool {
        if path.isEmpty { return allowEmpty }
        guard path.utf8.count <= 8_192, !path.hasPrefix("/"), !path.contains("\\"), !path.contains(":"),
              path.rangeOfCharacter(from: .controlCharacters) == nil else { return false }
        return path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
            !$0.isEmpty && $0 != "." && $0 != ".."
        }
    }

    /// 规整显示名时保留目录与扩展名；真实路径遍历不属于可修复的名称问题。
    static func sanitizedRelativePath(_ path: String) -> String? {
        guard path.utf8.count <= 8_192, !path.hasPrefix("/"), !path.contains("\\") else { return nil }
        let rawComponents = path.split(separator: "/", omittingEmptySubsequences: false)
        guard rawComponents.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              path.range(of: #"(?:^|/)[A-Za-z]:"#, options: .regularExpression) == nil else { return nil }
        let controls = CharacterSet.controlCharacters
        let components = rawComponents.map { substring -> String in
            String(substring.map { character -> Character in
                let hostile = character == ":" || character.unicodeScalars.contains { controls.contains($0) }
                return hostile ? "_" : character
            })
        }
        guard let last = components.last,
              ["lrc", "srt", "vtt", "txt"].contains((last as NSString).pathExtension.lowercased()),
              !(last as NSString).deletingPathExtension.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let candidate = components.joined(separator: "/")
        return isSafeRelativePath(candidate) ? candidate : nil
    }

    static func validateAssetPath(_ asset: SubtitleLibraryAsset) throws {
        guard SubtitleContentHash.isValid(asset.id), ["lrc", "srt", "vtt", "txt"].contains(asset.format),
              asset.relativeStoragePath == "Assets/\(asset.id).\(asset.format)", asset.byteCount > 0,
              asset.byteCount <= SubtitleArchiveLimits.default.maximumSubtitleBytes else {
            throw SubtitleLibraryError.invalid("字幕资产索引路径无效，原数据已保留。")
        }
    }

    private static func taskDirectory(importID: String, in directory: URL) throws -> URL {
        guard UUID(uuidString: importID) != nil else { throw SubtitleLibraryError.invalid("无效导入任务 ID。") }
        return directory.appendingPathComponent("Imports", isDirectory: true).appendingPathComponent(importID, isDirectory: true)
    }

    private static func writeManifest(_ manifest: SubtitleImportManifest, in directory: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(manifest).write(to: directory.appendingPathComponent("manifest.json"), options: .atomic)
    }

    private static func readManifest(in directory: URL) throws -> SubtitleImportManifest {
        let data = try Data(contentsOf: directory.appendingPathComponent("manifest.json"))
        let manifest = try JSONDecoder().decode(SubtitleImportManifest.self, from: data)
        guard UUID(uuidString: manifest.importID) != nil,
              manifest.packageID == nil || SubtitleContentHash.isValid(manifest.packageID!) else {
            throw SubtitleLibraryError.invalid("导入清单身份无效。")
        }
        for asset in manifest.assets { try validateAssetPath(asset) }
        return manifest
    }

    private static func discardTask(directory: URL, manifest: SubtitleImportManifest,
                                     retaining assetIDs: Set<String>, libraryDirectory: URL) throws {
        guard directory.standardizedFileURL == (try taskDirectory(importID: manifest.importID, in: libraryDirectory)).standardizedFileURL else {
            throw SubtitleLibraryError.invalid("导入清理目录不一致。")
        }
        for asset in manifest.assets where !assetIDs.contains(asset.id) {
            try validateAssetPath(asset)
            let url = libraryDirectory.appendingPathComponent(asset.relativeStoragePath)
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        }
        try FileManager.default.removeItem(at: directory)
    }
}
