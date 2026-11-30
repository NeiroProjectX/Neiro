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

    init(extractor: @escaping Extractor = { archive, destination, originalFileName, progress in
        try await SubtitleArchiveReader.extract(archiveURL: archive, destination: destination,
                                                originalFileName: originalFileName, progress: progress)
    }) {
        self.extractor = extractor
    }

    /// 在独立任务中执行复制、哈希、解码和资产写入，避免阻塞播放界面。
    func prepare(archiveURL: URL, libraryDirectory: URL, importID: String,
                 existingAssets: [SubtitleLibraryAsset],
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
        let extraction = try await extractor(stagingURL, extractionDirectory, archiveURL.lastPathComponent, progress)
        let existingByID = Dictionary(uniqueKeysWithValues: existingAssets.map { ($0.id, $0) })
        var diagnostics = extraction.diagnostics
        var assets: [String: SubtitlePreparedAsset] = [:]
        var groups: [String: SubtitleWorkGroup] = [:]
        var entries: [SubtitleLibraryEntry] = []
        entries.reserveCapacity(extraction.entries.count)
        var seenEntryIDs = Set<String>()
        var occurrencesByPath: [String: Set<UInt32>] = [:]
        var processedBytes: Int64 = 0
        let canonicalRoot = extractionDirectory.standardizedFileURL.resolvingSymlinksInPath().path + "/"
        var sanitizedPaths = 0
        let totalEntries = extraction.entries.count
        for (entryIndex, entry) in extraction.entries.enumerated() {
            try Task.checkCancellation()
            try autoreleasepool {
                var displayPath = entry.relativePath
                if !Self.isSafeRelativePath(displayPath) {
                    // 非 UTF-8 编码文件名规整后入库；坏名字只影响自己，不中止导入。
                    guard let sanitized = Self.sanitizedRelativePath(displayPath) else {
                        diagnostics.append(.init(path: String(displayPath.prefix(120)),
                                                 message: "字幕文件名无法解析为有效编码，已跳过该文件。"))
                        return
                    }
                    displayPath = sanitized
                    sanitizedPaths += 1
                }
                try Self.validateEntry(entry, logicalPath: displayPath, beneath: canonicalRoot)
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
                let entryID = SubtitleLibraryEntry.stableID(packageID: packageID,
                    originalPath: displayPath, occurrence: occurrence)
                let data = try Data(contentsOf: entry.fileURL, options: .mappedIfSafe)
                processedBytes += Int64(data.count)
                if entryIndex % 200 == 0 || entryIndex == totalEntries - 1 {
                    progress?(SubtitleArchiveProgress(
                        phase: .processing,
                        entriesProcessed: entryIndex + 1,
                        totalEntries: totalEntries,
                        decodedBytes: processedBytes,
                        currentPath: (entry.relativePath as NSString).lastPathComponent
                    ))
                }
                guard !data.isEmpty else {
                    // 空文件不生成字幕资产，也不记录处理诊断。
                    return
                }
                let id = SubtitleContentHash.string(data)
                let format = (displayPath as NSString).pathExtension.lowercased()
                let asset: SubtitleLibraryAsset
                if let cached = assets[id] {
                    asset = cached.asset
                } else {
                    var parsed = SubtitleLibraryAsset(id: id, relativeStoragePath: "Assets/\(id).\(format)",
                                                     byteCount: Int64(data.count), format: format, isSynchronized: false)
                    parsed.encoding = existingByID[id]?.encoding ?? .automatic
                    do {
                        let document = try SubtitleTextDecoder.document(from: data, encoding: parsed.encoding, fileExtension: format)
                        if let detected = document.detectedEncoding, parsed.encoding == .automatic {
                            parsed.encoding = detected
                        }
                        parsed.isSynchronized = document.isSynchronized
                        parsed.parseIssue = document.diagnostics.isEmpty ? nil : document.diagnostics.joined(separator: "\n")
                        parsed.endingSeconds = document.endingSeconds
                    } catch SubtitleTextDecodingError.emptyContent {
                        diagnostics.append(.init(path: displayPath, message: "字幕没有可显示文本，未导入。"))
                        return
                    } catch {
                        // 保留原始字节，用户之后仍可重新选择旧编码。
                        parsed.parseIssue = NetworkErrorText.message(for: error, fallback: "操作失败，请稍后重试")
                    }
                    asset = parsed
                    assets[id] = SubtitlePreparedAsset(asset: parsed, stagedURL: entry.fileURL)
                }
                if let issue = asset.parseIssue { diagnostics.append(.init(path: displayPath, message: issue)) }
                let grouping = SubtitleGrouping.group(path: displayPath, packageName: archiveURL.lastPathComponent)
                let groupID = SubtitleContentHash.identity([packageID, grouping.scopePath,
                                                            grouping.sourceID ?? "", grouping.issue ?? ""])
                if groups[groupID] == nil {
                    groups[groupID] = SubtitleWorkGroup(id: groupID, packageID: packageID,
                        scopePath: grouping.scopePath, detectedSourceID: grouping.sourceID,
                        recognitionIssue: grouping.issue, resolvedWork: nil)
                }
                entries.append(SubtitleLibraryEntry(
                    id: entryID, packageID: packageID,
                    groupID: groupID, assetID: id, originalPath: displayPath,
                    relativeTrackPath: grouping.relativeTrackPath, occurrence: occurrence
                ))
            }
        }
        if sanitizedPaths > 0 {
            diagnostics.append(.init(path: archiveURL.lastPathComponent,
                message: String(format: NeiroLocalization.string("%lld 个字幕文件名含无法解析的编码，已自动规整后导入。"),
                                sanitizedPaths)))
        }
        guard !entries.isEmpty else {
            let detail = diagnostics.prefix(3).map { "\($0.path)：\($0.message)" }.joined(separator: "\n")
            throw SubtitleLibraryError.invalid("压缩包中没有可保存的 LRC、SRT、VTT 或 TXT 字幕。" + (detail.isEmpty ? "" : "\n" + detail))
        }
        let preparedAssets = assets.values.sorted { $0.asset.id < $1.asset.id }
        manifest.phase = .inspected
        manifest.assets = preparedAssets.map { existingByID[$0.asset.id] ?? $0.asset }
        // 先记录预期资产，再把文件移入正式资产目录。
        try Self.writeManifest(manifest, in: taskDirectory)
        let repaired = try Self.installAssets(preparedAssets, existing: existingByID, directory: libraryDirectory)
        manifest.phase = .assetsPrepared
        try Self.writeManifest(manifest, in: taskDirectory)
        return SubtitlePreparedImport(
            package: SubtitleImportPackage(id: packageID, fileName: archiveURL.lastPathComponent,
                importedAt: Date(), byteCount: copied.bytes, diagnostics: diagnostics, contentHash: copied.hash),
            groups: groups.values.sorted { $0.id < $1.id }, entries: entries,
            assets: preparedAssets, repairedAssets: repaired
        )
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
                            guard let data = try input.read(upToCount: 262_144), !data.isEmpty else { return false }
                            count += Int64(data.count)
                            guard count <= SubtitleArchiveLimits.default.maximumInputBytes else {
                                throw SubtitleLibraryError.invalid("所选压缩包超过导入大小上限。")
                            }
                            if count >= nextSpaceCheck {
                                try Self.ensureDiskSpace(in: destination.deletingLastPathComponent(), additionalBytes: Int64(data.count))
                                nextSpaceCheck = count + 1_048_576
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

    private static func installAssets(_ prepared: [SubtitlePreparedAsset],
                                      existing: [String: SubtitleLibraryAsset], directory: URL) throws -> Int {
        var repaired = 0
        for item in prepared {
            try Task.checkCancellation()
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
                }
                let bytes = try Data(contentsOf: item.stagedURL, options: .mappedIfSafe)
                guard SubtitleContentHash.string(bytes) == asset.id else {
                    throw SubtitleLibraryError.invalid("暂存字幕在提交前发生改变：\(item.asset.id)")
                }
        // 清单已记录该资产，同卷移动即可避免再次复制字幕文件。
                if FileManager.default.fileExists(atPath: destination.path) {
                    _ = try FileManager.default.replaceItemAt(destination, withItemAt: item.stagedURL)
                } else {
                    try FileManager.default.moveItem(at: item.stagedURL, to: destination)
                }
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

    private static func validateEntry(_ entry: SubtitleArchiveEntry, logicalPath: String, beneath canonicalRoot: String) throws {
        guard isSafeRelativePath(logicalPath),
              entry.byteCount >= 0, entry.byteCount <= SubtitleArchiveLimits.default.maximumSubtitleBytes,
              ["lrc", "srt", "vtt", "txt"].contains((logicalPath as NSString).pathExtension.lowercased()) else {
            throw SubtitleLibraryError.invalid("归档读取器返回了无效字幕路径：\(entry.relativePath)")
        }
        guard entry.fileURL.standardizedFileURL.resolvingSymlinksInPath().path.hasPrefix(canonicalRoot) else {
            throw SubtitleLibraryError.invalid("归档条目逃逸暂存目录：\(entry.relativePath)")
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
