import Foundation
import Darwin

protocol TemporaryStorageClearing: Sendable {
    func clearExpired() async throws -> Int64
}

/// 仅处理重建型 HTTP 缓存和过期普通临时文件，不删除目录或跟随符号链接。
struct TemporaryStorageCleaner: TemporaryStorageClearing {
    @MainActor private static var applicationStartedAt: Date?
    let root: URL
    let sessionStartedAt: Date?
    var now: @Sendable () -> Date = { Date() }
    var clearNetworkCache: @Sendable () -> Int64 = { 0 }

    @MainActor static func markApplicationStarted() {
        if applicationStartedAt == nil { applicationStartedAt = Date() }
    }

    @MainActor static func production(root: URL) -> TemporaryStorageCleaner {
        TemporaryStorageCleaner(root: root, sessionStartedAt: applicationStartedAt, clearNetworkCache: {
            let cache = URLCache.shared
            let before = cache.currentDiskUsage
            cache.removeAllCachedResponses()
            return Int64(max(0, before - cache.currentDiskUsage))
        })
    }

    func clearExpired() async throws -> Int64 {
        let root = root
        let started = sessionStartedAt
        let files = try await Task.detached(priority: .utility) {
            guard let started else { throw ClearError.coordination }
            return try Self.clearFiles(in: root, olderThan: started)
        }.value
        let (total, overflow) = files.addingReportingOverflow(clearNetworkCache())
        guard !overflow else { throw ClearError.io }
        return total
    }

    static func clearFiles(in root: URL, olderThan cutoff: Date) throws -> Int64 {
        let manager = FileManager.default
        guard manager.fileExists(atPath: root.path) else { return 0 }
        let rootInfo = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard rootInfo.isDirectory == true, rootInfo.isSymbolicLink != true else { throw ClearError.coordination }
        let canonicalRoot = root.standardizedFileURL.resolvingSymlinksInPath()
        guard canonicalRoot.path != "/" else { throw ClearError.coordination }
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey,
            .creationDateKey, .contentModificationDateKey, .contentAccessDateKey, .fileSizeKey]
        let openedFiles = openFilePaths()
        var enumerationError: Error?
        guard let entries = manager.enumerator(at: canonicalRoot, includingPropertiesForKeys: Array(keys),
            errorHandler: { _, error in enumerationError = error; return false }) else { throw ClearError.io }
        var removed: Int64 = 0
        for case let file as URL in entries {
            try Task.checkCancellation()
            let info = try file.resourceValues(forKeys: keys)
            if info.isSymbolicLink == true { entries.skipDescendants(); continue }
            // 标准缓存路径解析失败时图片/音频可能落在 tmp/neiro，必须交回各自协调清理器。
            if file == canonicalRoot.appendingPathComponent("neiro", isDirectory: true) {
                entries.skipDescendants()
                continue
            }
            guard info.isRegularFile == true,
                  let created = info.creationDate, let modified = info.contentModificationDate,
                  let accessed = info.contentAccessDate, let size = info.fileSize,
                  created < cutoff, modified < cutoff, accessed < cutoff,
                  file.resolvingSymlinksInPath().path.hasPrefix(canonicalRoot.path + "/"),
                  !openedFiles.contains(file.resolvingSymlinksInPath().path) else { continue }
            // 删除前重读时间，避免扫描后已被新会话访问的文件被误清理。
            var currentFile = file
            currentFile.removeAllCachedResourceValues()
            let latest = try currentFile.resourceValues(forKeys: keys)
            guard latest.isRegularFile == true, latest.isSymbolicLink != true,
                  let lastAccess = latest.contentAccessDate, let lastWrite = latest.contentModificationDate,
                  lastAccess < cutoff, lastWrite < cutoff else { continue }
            let (total, overflow) = removed.addingReportingOverflow(Int64(size))
            guard !overflow else { throw ClearError.io }
            try manager.removeItem(at: file)
            removed = total
        }
        if let enumerationError { throw enumerationError }
        return removed
    }

    /// 保留本进程仍持有文件描述符的旧文件，例如正在播放的媒体临时文件。
    private static func openFilePaths() -> Set<String> {
        var paths: Set<String> = []
        for descriptor in 0..<getdtablesize() {
            var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            let result = buffer.withUnsafeMutableBufferPointer { pointer in
                fcntl(descriptor, F_GETPATH, pointer.baseAddress!)
            }
            if result != -1 {
                paths.insert(URL(fileURLWithPath: String(cString: buffer)).resolvingSymlinksInPath().path)
            }
        }
        return paths
    }
}
