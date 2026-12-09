import Foundation

struct SubtitleArchiveLimits: Sendable {
    static let `default` = SubtitleArchiveLimits()

    var maximumInputBytes: Int64 = 4 * 1024 * 1024 * 1024
    var maximumSubtitleBytes: Int64 = 8 * 1024 * 1024
    /// 只累计保留的字幕，内层压缩包与其他媒体不占此配额。
    var maximumOutputBytes: Int64 = 2 * 1024 * 1024 * 1024
    var maximumDecodedBytes: Int64 = 32 * 1024 * 1024 * 1024
    var maximumDecoderMemoryBytes: Int64 = 128 * 1024 * 1024
    var maximumDictionaryBytes: Int64 = 64 * 1024 * 1024
    var maximumStagingBytes: Int64 = 8 * 1024 * 1024 * 1024
    var minimumFreeDiskBytes: Int64 = 64 * 1024 * 1024
    var maximumPathMetadataBytes: Int64 = 128 * 1024 * 1024
    var maximumEntries: UInt32 = 250_000
    var maximumContainerDepth: UInt32 = 8
    var maximumPathComponents: UInt32 = 32
    var maximumPathBytes: UInt32 = 4_096
    var maximumDurationSeconds: UInt32 = 15 * 60

    fileprivate func native() throws -> NeiroArchiveLimits {
        let byteLimits = [maximumInputBytes, maximumSubtitleBytes, maximumOutputBytes,
                          maximumDecodedBytes, maximumDecoderMemoryBytes, maximumDictionaryBytes,
                          maximumStagingBytes, maximumPathMetadataBytes]
        guard byteLimits.allSatisfy({ $0 > 0 }), minimumFreeDiskBytes >= 0, maximumEntries > 0,
              maximumContainerDepth > 0, maximumPathComponents > 0,
              maximumPathBytes > 0, maximumDurationSeconds > 0 else {
            throw SubtitleLibraryError.invalid("压缩包处理限额无效。")
        }
        return NeiroArchiveLimits(
            maximum_input_bytes: UInt64(maximumInputBytes),
            maximum_subtitle_bytes: UInt64(maximumSubtitleBytes),
            maximum_output_bytes: UInt64(maximumOutputBytes),
            maximum_decoded_bytes: UInt64(maximumDecodedBytes),
            maximum_memory_bytes: UInt64(maximumDecoderMemoryBytes),
            maximum_dictionary_bytes: UInt64(maximumDictionaryBytes),
            maximum_staging_bytes: UInt64(maximumStagingBytes),
            minimum_free_disk_bytes: UInt64(minimumFreeDiskBytes),
            maximum_entries: maximumEntries,
            maximum_container_depth: maximumContainerDepth,
            maximum_path_components: maximumPathComponents,
            maximum_path_bytes: maximumPathBytes,
            maximum_duration_seconds: maximumDurationSeconds
        )
    }
}

struct SubtitleArchiveEntry: Sendable {
    let relativePath: String
    let fileURL: URL
    let byteCount: Int64
    /// 同一完整 UTF-8 路径的文件出现次序；首次为 0，重导相同压缩包时保持稳定。
    var occurrence: UInt32 = 0
}

struct SubtitleArchiveExtraction: Sendable {
    let entries: [SubtitleArchiveEntry]
    let diagnostics: [SubtitleImportDiagnostic]
    var wasCancelled: Bool = false
}

struct SubtitleArchiveProgress: Sendable {
    enum Phase: String, Sendable {
        case extracting
        case processing
    }
    var phase: Phase = .extracting
    let entriesProcessed: Int
    var totalEntries: Int? = nil
    let decodedBytes: Int64
    let currentPath: String
}

struct SubtitleArchiveError: LocalizedError, Sendable {
    enum Reason: Sendable, Equatable {
        case invalid, unsupported, encrypted, multivolume, unsafePath, limit, io
    }
    let reason: Reason
    let path: String
    let detail: String

    var errorDescription: String? {
        let message: String
        switch reason {
        case .invalid: message = "压缩包校验或解析失败。"
        case .unsupported: message = "暂不支持此压缩格式或压缩方法。"
        case .encrypted: message = "暂不支持带密码的压缩包，请先移除密码后重新导入。"
        case .multivolume: message = "暂不支持分卷压缩包，请先合并为单个 ZIP、7z 或 RAR 文件。"
        case .unsafePath: message = "压缩包包含不安全路径、链接或特殊文件，已停止导入。"
        case .limit: message = "压缩包超过字幕导入的大小、数量、解码内存或处理时间上限。"
        case .io: message = "无法读取压缩包或写入字幕临时文件。"
        }
        var parts = [message]
        if !path.isEmpty { parts.append("文件：\(path)") }
        let diagnostic = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        if !diagnostic.isEmpty { parts.append("诊断：\(diagnostic)") }
        return parts.joined(separator: "\n")
    }
}

enum SubtitleArchiveReader {
    private static let worker = DispatchQueue(label: "com.neiro.subtitle-archive", qos: .utility)

    static func extract(
        archiveURL: URL,
        destination: URL,
        originalFileName: String? = nil,
        limits: SubtitleArchiveLimits = .default,
        preserveOnCancel: Bool = false,
        progress: (@Sendable (SubtitleArchiveProgress) -> Void)? = nil
    ) async throws -> SubtitleArchiveExtraction {
        try Task.checkCancellation()
        let job = try NativeArchiveJob(limits: limits)
        job.setPreserveOnCancel(preserveOnCancel)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                worker.async {
                    do {
                        let result = try run(job: job, archiveURL: archiveURL, destination: destination,
                                             originalFileName: originalFileName, preserveOnCancel: preserveOnCancel,
                                             progress: progress)
                        continuation.resume(returning: result)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            job.cancel()
        }
    }

    private static func run(
        job: NativeArchiveJob,
        archiveURL: URL,
        destination: URL,
        originalFileName: String?,
        preserveOnCancel: Bool,
        progress: (@Sendable (SubtitleArchiveProgress) -> Void)?
    ) throws -> SubtitleArchiveExtraction {
        guard archiveURL.isFileURL, destination.isFileURL else {
            throw SubtitleLibraryError.invalid("字幕解压仅接受本地暂存文件。")
        }
        let sourceName = originalFileName ?? archiveURL.lastPathComponent
        if sourceName.range(of: #"\.(?:7z|zip)\.[0-9]{3,}$"#, options: [.regularExpression, .caseInsensitive]) != nil {
            throw SubtitleArchiveError(reason: .multivolume, path: sourceName,
                                       detail: "A numbered archive volume was selected.")
        }
        let manager = FileManager.default
        var isDirectory = ObjCBool(false)
        if manager.fileExists(atPath: destination.path, isDirectory: &isDirectory) {
            let values = try destination.resourceValues(forKeys: [.isSymbolicLinkKey])
            guard isDirectory.boolValue, values.isSymbolicLink != true,
                  try manager.contentsOfDirectory(atPath: destination.path).isEmpty else {
                throw SubtitleLibraryError.invalid("字幕解压目标必须是空的暂存目录。")
            }
        } else {
            try manager.createDirectory(at: destination, withIntermediateDirectories: true)
        }
        let callback = NativeArchiveCallback(maximumPathMetadataBytes: job.limits.maximumPathMetadataBytes, progress: progress)
        let knownExtension = (sourceName as NSString).pathExtension.lowercased()
        if ["zip", "7z", "rar"].contains(knownExtension) {
            let input = try FileHandle(forReadingFrom: archiveURL)
            let prefix: Data
            do {
                prefix = try input.read(upToCount: 8) ?? Data()
                try input.close()
            } catch {
                try? input.close()
                throw error
            }
            let expectedSignature: [String: [UInt8]] = ["zip": [0x50, 0x4b], "7z": [0x37, 0x7a, 0xbc, 0xaf], "rar": [0x52, 0x61, 0x72, 0x21]]
            if let expected = expectedSignature[knownExtension], !prefix.starts(with: expected) {
                callback.diagnostics.append(SubtitleImportDiagnostic(path: sourceName,
                    message: "文件扩展名与实际压缩格式不同，已按文件签名读取。"))
            }
        }
        let context = Unmanaged.passUnretained(callback).toOpaque()
        let status = archiveURL.path.withCString { source in
            destination.path.withCString { output in
                neiro_archive_extract(job.pointer, source, output, nativeArchiveEvent, context)
            }
        }
        if let error = callback.pathError { throw error }
        var diagnostics = callback.diagnostics
        if let summary = callback.collisionSummary {
            diagnostics.append(.init(path: sourceName, message: summary))
        }
        guard status == Int32(NEIRO_ARCHIVE_OK.rawValue) else {
            if status == Int32(NEIRO_ARCHIVE_CANCELLED.rawValue) {
                if preserveOnCancel, !callback.entries.isEmpty {
                    return SubtitleArchiveExtraction(entries: callback.entries, diagnostics: diagnostics, wasCancelled: true)
                }
                throw CancellationError()
            }
            let reason: SubtitleArchiveError.Reason
            switch status {
            case Int32(NEIRO_ARCHIVE_UNSUPPORTED.rawValue): reason = .unsupported
            case Int32(NEIRO_ARCHIVE_ENCRYPTED.rawValue): reason = .encrypted
            case Int32(NEIRO_ARCHIVE_MULTIVOLUME.rawValue): reason = .multivolume
            case Int32(NEIRO_ARCHIVE_UNSAFE_PATH.rawValue): reason = .unsafePath
            case Int32(NEIRO_ARCHIVE_LIMIT.rawValue): reason = .limit
            case Int32(NEIRO_ARCHIVE_IO.rawValue): reason = .io
            default: reason = .invalid
            }
            throw SubtitleArchiveError(
                reason: reason,
                path: String(cString: neiro_archive_error_path(job.pointer)),
                detail: String(cString: neiro_archive_error(job.pointer))
            )
        }
        return SubtitleArchiveExtraction(entries: callback.entries, diagnostics: diagnostics)
    }
}

// 跨线程只允许操作 C++ 任务的原子取消标记。
private final class NativeArchiveJob: @unchecked Sendable {
    let pointer: OpaquePointer
    let limits: SubtitleArchiveLimits

    init(limits: SubtitleArchiveLimits) throws {
        guard let pointer = neiro_archive_job_create(try limits.native()) else {
            throw SubtitleLibraryError.unavailable("无法创建字幕解压任务。")
        }
        self.pointer = pointer
        self.limits = limits
    }

    func setPreserveOnCancel(_ preserve: Bool) { neiro_archive_job_set_preserve_on_cancel(pointer, preserve ? 1 : 0) }
    func cancel() { neiro_archive_job_cancel(pointer) }
    deinit { neiro_archive_job_destroy(pointer) }
}

// 归档任务在同一工作线程中创建、使用和读取，C 回调不会离开这次任务。
private final class NativeArchiveCallback {
    var entries: [SubtitleArchiveEntry] = []
    var diagnostics: [SubtitleImportDiagnostic] = []
    let progress: (@Sendable (SubtitleArchiveProgress) -> Void)?
    var pathError: SubtitleArchiveError?
    private var paths: [String: RegisteredPath] = [:]
    private var pathMetadataBytes: Int64 = 0
    private let maximumPathMetadataBytes: Int64
    private var pendingFile: (path: String, occurrence: UInt32)?
    private var collisionCount = 0
    private static let maximumDetailedCollisions = 100
    private static let posixLocale = Locale(identifier: "en_US_POSIX")

    private final class RegisteredPath {
        let originalPath: String
        var hasDirectory = false
        var hasFile = false
        var firstSpellingFileCount: UInt32 = 0
        var otherSpellingFileCounts: [Data: UInt32] = [:]
        var reportedCollision = false

        init(originalPath: String) { self.originalPath = originalPath }
    }

    init(maximumPathMetadataBytes: Int64, progress: (@Sendable (SubtitleArchiveProgress) -> Void)?) {
        self.maximumPathMetadataBytes = maximumPathMetadataBytes
        self.progress = progress
    }

    func register(path: String, scope: String, isDirectory: Bool) -> Bool {
        pendingFile = nil
        let prefix = scope.isEmpty ? "" : scope + "/"
        guard path.utf8.starts(with: prefix.utf8) else {
            pathError = SubtitleArchiveError(reason: .invalid, path: path, detail: "Archive member is outside its declared container scope.")
            return false
        }
        let separator = UInt8(ascii: "/")
        let components = path.utf8.dropFirst(prefix.utf8.count).split(separator: separator, omittingEmptySubsequences: false)
        guard !components.isEmpty else {
            pathError = SubtitleArchiveError(reason: .invalid, path: path, detail: "Archive member has an empty container-local path.")
            return false
        }
        var partialBytes = Array(prefix.utf8)
        for (index, component) in components.enumerated() {
            // 容器本身是文件，只登记其前缀下的组件；相同路径共用出现次序。
            if index > 0 { partialBytes.append(separator) }
            partialBytes.append(contentsOf: component)
            let partialPath = String(decoding: partialBytes, as: UTF8.self)
            let directory = index < components.count - 1 || isDirectory
            let key = partialPath
                .folding(options: .caseInsensitive, locale: Self.posixLocale)
                .precomposedStringWithCanonicalMapping
            let record: RegisteredPath
            if let existing = paths[key] {
                record = existing
            } else {
                guard reserveMetadata(Int64(partialPath.utf8.count + key.utf8.count + 160), path: path) else { return false }
                record = RegisteredPath(originalPath: partialPath)
                paths[key] = record
            }
            let sameSpelling = record.originalPath.utf8.elementsEqual(partialPath.utf8)
            if !sameSpelling || (directory ? record.hasFile : record.hasDirectory)
                || (!directory && record.hasFile) {
                reportCollision(record, path: path)
            }
            if directory {
                record.hasDirectory = true
            } else {
                let occurrence: UInt32
                if sameSpelling {
                    occurrence = record.firstSpellingFileCount
                    record.firstSpellingFileCount += 1
                } else {
                    // 字符串比较会合并 NFC/NFD，出现次序必须按原始 UTF-8 字节计算。
                    let spelling = Data(partialPath.utf8)
                    if record.otherSpellingFileCounts[spelling] == nil {
                        guard reserveMetadata(Int64(spelling.count + 96), path: path) else { return false }
                    }
                    occurrence = record.otherSpellingFileCounts[spelling, default: 0]
                    record.otherSpellingFileCounts[spelling] = occurrence + 1
                }
                record.hasFile = true
                pendingFile = (path, occurrence)
            }
        }
        return true
    }

    func appendEntry(path: String, fileURL: URL, byteCount: Int64) -> Bool {
        guard let pendingFile, pendingFile.path.utf8.elementsEqual(path.utf8) else {
            pathError = SubtitleArchiveError(reason: .invalid, path: path, detail: "Archive output has no matching path occurrence.")
            return false
        }
        self.pendingFile = nil
        entries.append(.init(relativePath: path, fileURL: fileURL, byteCount: byteCount, occurrence: pendingFile.occurrence))
        return true
    }

    var collisionSummary: String? {
        guard collisionCount > Self.maximumDetailedCollisions else { return nil }
        return "另有 \(collisionCount - Self.maximumDetailedCollisions) 处逻辑重名，已分别保留原始路径和来源次序；不会覆盖其他字幕。"
    }

    private func reserveMetadata(_ bytes: Int64, path: String) -> Bool {
        guard bytes <= maximumPathMetadataBytes - pathMetadataBytes else {
            pathError = SubtitleArchiveError(reason: .limit, path: path, detail: "Archive path metadata budget exceeded.")
            return false
        }
        pathMetadataBytes += bytes
        return true
    }

    private func reportCollision(_ record: RegisteredPath, path: String) {
        guard !record.reportedCollision else { return }
        record.reportedCollision = true
        collisionCount += 1
        guard collisionCount <= Self.maximumDetailedCollisions else { return }
        diagnostics.append(.init(path: path,
            message: "逻辑名称与「\(record.originalPath)」重叠，已独立保留原始路径和来源次序，入库时按内容去重。"))
    }
}

private let nativeArchiveEvent: NeiroArchiveEvent = { context, kind, path, detail, bytes, entries, decoded in
    guard let context, let path, let detail else { return Int32(NEIRO_ARCHIVE_INVALID.rawValue) }
    return autoreleasepool {
        let callback = Unmanaged<NativeArchiveCallback>.fromOpaque(context).takeUnretainedValue()
        let relativePath = String(cString: path)
        switch kind {
        case Int32(NEIRO_ARCHIVE_EVENT_PATH.rawValue):
            guard callback.register(path: relativePath, scope: String(cString: detail), isDirectory: bytes == 1) else {
                return callback.pathError?.reason == .limit ? Int32(NEIRO_ARCHIVE_LIMIT.rawValue) : Int32(NEIRO_ARCHIVE_INVALID.rawValue)
            }
        case Int32(NEIRO_ARCHIVE_EVENT_ENTRY.rawValue):
            guard callback.appendEntry(path: relativePath, fileURL: URL(fileURLWithPath: String(cString: detail)), byteCount: Int64(bytes)) else {
                return Int32(NEIRO_ARCHIVE_INVALID.rawValue)
            }
        case Int32(NEIRO_ARCHIVE_EVENT_DIAGNOSTIC.rawValue):
            callback.diagnostics.append(SubtitleImportDiagnostic(path: relativePath, message: String(cString: detail)))
        case Int32(NEIRO_ARCHIVE_EVENT_PROGRESS.rawValue):
            callback.progress?(SubtitleArchiveProgress(entriesProcessed: Int(entries), decodedBytes: Int64(decoded), currentPath: relativePath))
        default: break
        }
        return Int32(NEIRO_ARCHIVE_OK.rawValue)
    }
}
