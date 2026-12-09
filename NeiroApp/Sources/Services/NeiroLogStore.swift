import Foundation
import OSLog
import Observation

/// 应用内运行日志的严重级别。
enum NeiroLogLevel: String, CaseIterable, Codable, Sendable, Identifiable {
    case debug
    case info
    case warning
    case error

    var id: String { rawValue }

    var displayTitle: String {
        switch self {
        case .debug: "Debug"
        case .info: "Info"
        case .warning: "Warning"
        case .error: "Error"
        }
    }

    var badgeText: String {
        switch self {
        case .debug: "DEBUG"
        case .info: "INFO"
        case .warning: "WARNING"
        case .error: "ERROR"
        }
    }
}

/// 运行日志界面的级别筛选选项；全语言统一使用英文级别术语保持排版一致。
enum NeiroLogFilter: String, CaseIterable, Identifiable {
    case all
    case debug
    case info
    case warning
    case error

    var id: String { rawValue }

    var displayTitle: String {
        switch self {
        case .all: "All"
        case .debug: "Debug"
        case .info: "Info"
        case .warning: "Warning"
        case .error: "Error"
        }
    }

    var targetLevel: NeiroLogLevel? {
        switch self {
        case .all: nil
        case .debug: .debug
        case .info: .info
        case .warning: .warning
        case .error: .error
        }
    }
}

/// 单条可检索、可合并、可持久化与导出的应用运行日志。
struct NeiroLogEntry: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    var timestamp: Date
    let level: NeiroLogLevel
    let category: String
    let message: String
    let detail: String?
    var repeatCount: Int

    enum CodingKeys: String, CodingKey {
        case id
        case timestamp
        case level
        case category
        case message
        case detail
        case repeatCount
    }

    init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        level: NeiroLogLevel,
        category: String,
        message: String,
        detail: String? = nil,
        repeatCount: Int = 1
    ) {
        self.id = id
        self.timestamp = timestamp
        self.level = level
        self.category = category
        self.message = message
        self.detail = detail
        self.repeatCount = max(1, repeatCount)
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(UUID.self, forKey: .id)
        self.timestamp = try container.decode(Date.self, forKey: .timestamp)
        self.level = try container.decode(NeiroLogLevel.self, forKey: .level)
        self.category = try container.decode(String.self, forKey: .category)
        self.message = try container.decode(String.self, forKey: .message)
        self.detail = try container.decodeIfPresent(String.self, forKey: .detail)
        let decodedCount = try container.decodeIfPresent(Int.self, forKey: .repeatCount) ?? 1
        self.repeatCount = max(1, decodedCount)
    }

    func canCoalesce(with other: NeiroLogEntry, windowSeconds: TimeInterval) -> Bool {
        guard level == other.level,
              category == other.category,
              message == other.message,
              detail == other.detail else { return false }
        return abs(timestamp.timeIntervalSince(other.timestamp)) <= windowSeconds
    }
}

/// 统一脱敏鉴权凭据与敏感查询参数，避免导出与缓存泄露隐私数据。
enum NeiroLogSanitizer {
    private static let patterns: [(regex: NSRegularExpression, replacement: String)] = {
        let specs: [(String, String)] = [
            (#"(?i)(Bearer\s+)[A-Za-z0-9\-._~+/]+=*"#, "$1[REDACTED]"),
            (#"(?i)("?(?:password|token|authorization|secret|recommenderUuid)"?\s*[:=]\s*)"[^"]*""#, "$1\"[REDACTED]\""),
            (#"(?i)((?:^|[?&\s])(?:token|password|auth|key|secret)=)[^\s&]+"#, "$1[REDACTED]")
        ]
        return specs.compactMap { pattern, replacement in
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
            return (regex, replacement)
        }
    }()

    static func redact(_ raw: String) -> String {
        guard !raw.isEmpty else { return raw }
        var output = raw
        for item in patterns {
            let range = NSRange(output.startIndex..<output.endIndex, in: output)
            output = item.regex.stringByReplacingMatches(in: output, range: range, withTemplate: item.replacement)
        }
        return output
    }
}

/// 面向全应用各模块的轻量结构化日志入口，同时转发至系统 OSLog 与按天滚动的本地日志存储。
struct NeiroLogger: Sendable {
    let category: String
    private let osLogger: Logger

    init(subsystem: String = "com.neiro.app", category: String) {
        self.category = category
        self.osLogger = Logger(subsystem: subsystem, category: category)
    }

    func debug(_ message: String, detail: String? = nil) {
        record(level: .debug, message: message, detail: detail)
    }

    func info(_ message: String, detail: String? = nil) {
        record(level: .info, message: message, detail: detail)
    }

    func warning(_ message: String, detail: String? = nil) {
        record(level: .warning, message: message, detail: detail)
    }

    func error(_ message: String, detail: String? = nil) {
        record(level: .error, message: message, detail: detail)
    }

    private func record(level: NeiroLogLevel, message: String, detail: String?) {
        let safeMessage = NeiroLogSanitizer.redact(message)
        let safeDetail = detail.map { NeiroLogSanitizer.redact($0) }
        switch level {
        case .debug:
            osLogger.debug("[\(category, privacy: .public)] \(safeMessage, privacy: .public)")
        case .info:
            osLogger.info("[\(category, privacy: .public)] \(safeMessage, privacy: .public)")
        case .warning:
            osLogger.warning("[\(category, privacy: .public)] \(safeMessage, privacy: .public)")
        case .error:
            osLogger.error("[\(category, privacy: .public)] \(safeMessage, privacy: .public)")
        }
        NeiroLogCenter.enqueue(NeiroLogEntry(level: level, category: category, message: safeMessage, detail: safeDetail))
    }
}

/// 管理本地按天落盘日志、过期清理、突发重复合并以及界面倒序状态发布；
/// 所有重 I/O 与编码均在后台队列执行，内存仅保留最近窗口以保持 120Hz 滑动流畅度。
@MainActor
@Observable
final class NeiroLogCenter {
    static let shared = NeiroLogCenter()
    static let entryVisibleDefaultsKey = "neiro.developer.runtimeLogsVisible"
    /// 内存与列表视图保留上限，兼顾可查性与列表流畅度。
    nonisolated static let maxRetainedEntries = 800
    /// 本地按天日志保留天数；超期历史文件自动清理。
    nonisolated static let maxRetainedDays = 7
    /// 同模块同文案突发重复的合并时间窗（秒）。
    nonisolated static let coalesceWindowSeconds: TimeInterval = 5
    nonisolated private static let maxDailyFileBytes = 2_000_000
    nonisolated private static let maxTotalStorageBytes = 8_000_000
    nonisolated private static let dailyFilePrefix = "neiro-log-"
    nonisolated private static let dailyFileExtension = "ndjson"

    /// 始终按时间倒序存储（index 0 为最新日志），便于界面动态在顶部加载。
    private(set) var entries: [NeiroLogEntry] = []
    /// 每次写入或原地合并递增，驱动界面感知同数量合并更新。
    private(set) var revision: UInt64 = 0
    private(set) var isLoading = false
    private(set) var hasLoadedFromDisk = false
    private(set) var isEntryVisible: Bool

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let diskDirectory: URL
    @ObservationIgnored private var pendingBuffer: [NeiroLogEntry] = []
    @ObservationIgnored private var seenInMemoryIDs: Set<UUID> = []
    @ObservationIgnored private var flushTask: Task<Void, Never>?
    @ObservationIgnored private var writeGeneration: UInt64 = 0

    nonisolated private static let ioQueue = DispatchQueue(label: "com.neiro.runtimelogs.io", qos: .utility)

    init(defaults: UserDefaults = .standard, directory: URL? = nil) {
        self.defaults = defaults
        self.isEntryVisible = defaults.bool(forKey: Self.entryVisibleDefaultsKey)
        if let directory {
            self.diskDirectory = directory
        } else {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.diskDirectory = caches.appendingPathComponent("NeiroLogs", isDirectory: true)
        }
    }

    /// 供跨线程与非隔离作用域入队日志条目；派发至主线程统一收敛与合并。
    nonisolated static func enqueue(_ entry: NeiroLogEntry) {
        Task { @MainActor in
            NeiroLogCenter.shared.receive(entry)
        }
    }

    @discardableResult
    func toggleEntryVisibility() -> Bool {
        let next = !isEntryVisible
        isEntryVisible = next
        defaults.set(next, forKey: Self.entryVisibleDefaultsKey)
        return next
    }

    func loadFromDiskIfNeeded() async {
        guard !hasLoadedFromDisk, !isLoading else { return }
        isLoading = true
        let expectedGen = writeGeneration
        let dir = diskDirectory
        let loaded = await withCheckedContinuation { continuation in
            Self.ioQueue.async {
                _ = Self.pruneLogFiles(in: dir)
                continuation.resume(returning: Self.readPersistedEntries(in: dir))
            }
        }
        isLoading = false
        hasLoadedFromDisk = true
        guard expectedGen == writeGeneration else {
            return
        }
        if !loaded.isEmpty {
            let unseenFromDisk = loaded.filter { !seenInMemoryIDs.contains($0.id) }
            let combined = entries + unseenFromDisk
            var normalized = Self.coalesceAndSortDescending(combined)
            if normalized.count > Self.maxRetainedEntries {
                normalized.removeLast(normalized.count - Self.maxRetainedEntries)
            }
            for item in unseenFromDisk {
                seenInMemoryIDs.insert(item.id)
            }
            entries = normalized
            revision &+= 1
        }
    }

    func receive(_ entry: NeiroLogEntry) {
        seenInMemoryIDs.insert(entry.id)
        if seenInMemoryIDs.count > Self.maxRetainedEntries * 3 {
            seenInMemoryIDs = Set(entries.map(\.id))
            seenInMemoryIDs.insert(entry.id)
        }
        if let matchIndex = entries.prefix(3).firstIndex(where: {
            $0.canCoalesce(with: entry, windowSeconds: Self.coalesceWindowSeconds)
        }) {
            var updated = entries[matchIndex]
            updated.repeatCount += max(1, entry.repeatCount)
            updated.timestamp = max(updated.timestamp, entry.timestamp)
            if matchIndex == 0 {
                entries[0] = updated
            } else {
                entries.remove(at: matchIndex)
                entries.insert(updated, at: 0)
            }
        } else {
            let insertIndex = entries.firstIndex(where: { $0.timestamp <= entry.timestamp }) ?? entries.endIndex
            entries.insert(entry, at: insertIndex)
            if entries.count > Self.maxRetainedEntries {
                entries.removeLast(entries.count - Self.maxRetainedEntries)
            }
        }
        revision &+= 1

        if let pendingIndex = pendingBuffer.suffix(3).firstIndex(where: {
            $0.canCoalesce(with: entry, windowSeconds: Self.coalesceWindowSeconds)
        }) {
            var updatedPending = pendingBuffer[pendingIndex]
            updatedPending.repeatCount += max(1, entry.repeatCount)
            updatedPending.timestamp = max(updatedPending.timestamp, entry.timestamp)
            if pendingIndex == pendingBuffer.count - 1 {
                pendingBuffer[pendingIndex] = updatedPending
            } else {
                pendingBuffer.remove(at: pendingIndex)
                pendingBuffer.append(updatedPending)
            }
        } else {
            pendingBuffer.append(entry)
        }
        scheduleFlush()
    }

    func clearAll() {
        writeGeneration &+= 1
        entries.removeAll()
        pendingBuffer.removeAll()
        seenInMemoryIDs.removeAll()
        flushTask?.cancel()
        flushTask = nil
        hasLoadedFromDisk = true
        revision &+= 1
        let dir = diskDirectory
        Self.ioQueue.async {
            let fm = FileManager.default
            guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
            for file in files where file.pathExtension == Self.dailyFileExtension {
                try? fm.removeItem(at: file)
            }
        }
    }

    func flushNowForTesting() {
        flushPendingBatch()
    }

    func filteredEntries(filter: NeiroLogFilter, query: String) -> [NeiroLogEntry] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return entries.filter { entry in
            if let level = filter.targetLevel, entry.level != level {
                return false
            }
            guard !trimmed.isEmpty else { return true }
            if entry.message.localizedCaseInsensitiveContains(trimmed) { return true }
            if entry.category.localizedCaseInsensitiveContains(trimmed) { return true }
            if let detail = entry.detail, detail.localizedCaseInsensitiveContains(trimmed) { return true }
            return false
        }
    }

    func countsByFilter() -> [NeiroLogFilter: Int] {
        var counts: [NeiroLogFilter: Int] = [.all: entries.count, .debug: 0, .info: 0, .warning: 0, .error: 0]
        for entry in entries {
            switch entry.level {
            case .debug: counts[.debug, default: 0] += 1
            case .info: counts[.info, default: 0] += 1
            case .warning: counts[.warning, default: 0] += 1
            case .error: counts[.error, default: 0] += 1
            }
        }
        return counts
    }

    static func formattedText(for list: [NeiroLogEntry]) -> String {
        let formatter = Self.exportDateFormatter
        return list.map { entry in
            let ts = formatter.string(from: entry.timestamp)
            let repeatTag = entry.repeatCount > 1 ? " [x\(entry.repeatCount)]" : ""
            if let detail = entry.detail, !detail.isEmpty {
                return "[\(ts)] [\(entry.level.badgeText)] [\(entry.category)]\(repeatTag) \(entry.message)\n  \(detail.replacingOccurrences(of: "\n", with: "\n  "))"
            }
            return "[\(ts)] [\(entry.level.badgeText)] [\(entry.category)]\(repeatTag) \(entry.message)"
        }.joined(separator: "\n")
    }

    static func exportTemporaryFile(for list: [NeiroLogEntry]) throws -> URL {
        let stamp = fileNameFormatter.string(from: Date())
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Neiro-Logs-\(stamp).log")
        let body = formattedText(for: list)
        try body.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// 清理超出保留天数或总字节上限的按天日志文件，同时清理同目录下的 `neiro-runtime.log` 单文件日志。
    @discardableResult
    nonisolated static func pruneLogFiles(
        in directory: URL,
        referenceDate: Date = Date(),
        maxAgeDays: Int = maxRetainedDays,
        maxTotalBytes: Int = maxTotalStorageBytes,
        calendar: Calendar = .current
    ) -> Int {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]
        ) else {
            return 0
        }

        let cutoffDate = calendar.date(
            byAdding: .day,
            value: -max(1, maxAgeDays) + 1,
            to: calendar.startOfDay(for: referenceDate)
        ) ?? referenceDate

        var removedCount = 0
        var retainedDailyFiles: [(url: URL, dayDate: Date, size: Int)] = []

        for url in urls where url.pathExtension == dailyFileExtension {
            let fileName = url.lastPathComponent
            if let dayDate = parseDailyFileDate(fromFileName: fileName, calendar: calendar) {
                if dayDate < cutoffDate {
                    try? fm.removeItem(at: url)
                    removedCount += 1
                    continue
                }
                let values = try? url.resourceValues(forKeys: [.fileSizeKey])
                retainedDailyFiles.append((url: url, dayDate: dayDate, size: values?.fileSize ?? 0))
            } else if fileName == "runtime.ndjson" || fileName == "runtime.previous.ndjson" {
                let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                if let modified = values?.contentModificationDate, modified < cutoffDate {
                    try? fm.removeItem(at: url)
                    removedCount += 1
                } else {
                    let modDate = values?.contentModificationDate ?? Date.distantPast
                    retainedDailyFiles.append((url: url, dayDate: modDate, size: values?.fileSize ?? 0))
                }
            }
        }

        var totalBytes = retainedDailyFiles.reduce(0) { $0 + $1.size }
        if totalBytes > maxTotalBytes {
            let oldestFirst = retainedDailyFiles.sorted { $0.dayDate < $1.dayDate }
            for item in oldestFirst where totalBytes > maxTotalBytes {
                try? fm.removeItem(at: item.url)
                totalBytes -= item.size
                removedCount += 1
            }
        }

        return removedCount
    }

    // MARK: - 内部磁盘写入与合并排序

    private func scheduleFlush() {
        guard flushTask == nil else { return }
        flushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 450_000_000)
            guard let self, !Task.isCancelled else { return }
            self.flushTask = nil
            self.flushPendingBatch()
        }
    }

    private func flushPendingBatch() {
        guard !pendingBuffer.isEmpty else { return }
        let batch = pendingBuffer
        pendingBuffer.removeAll()
        let dir = diskDirectory
        Self.ioQueue.async {
            Self.appendEntries(batch, to: dir)
            _ = Self.pruneLogFiles(in: dir)
        }
    }

    nonisolated private static func dailyFileName(for date: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        let stamp = String(
            format: "%04d-%02d-%02d",
            parts.year ?? 1970,
            parts.month ?? 1,
            parts.day ?? 1
        )
        return "\(dailyFilePrefix)\(stamp).\(dailyFileExtension)"
    }

    nonisolated private static func parseDailyFileDate(fromFileName name: String, calendar: Calendar) -> Date? {
        let suffix = ".\(dailyFileExtension)"
        guard name.hasPrefix(dailyFilePrefix), name.hasSuffix(suffix) else { return nil }
        let start = name.index(name.startIndex, offsetBy: dailyFilePrefix.count)
        let end = name.index(name.endIndex, offsetBy: -suffix.count)
        guard start < end else { return nil }
        let stamp = String(name[start..<end])
        let parts = stamp.split(separator: "-")
        guard parts.count == 3,
              let year = Int(parts[0]),
              let month = Int(parts[1]),
              let day = Int(parts[2]) else { return nil }
        return calendar.date(from: DateComponents(year: year, month: month, day: day))
    }

    nonisolated private static func appendEntries(_ batch: [NeiroLogEntry], to directory: URL) {
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(date))
        }

        let grouped = Dictionary(grouping: batch) { dailyFileName(for: $0.timestamp) }
        for (fileName, dayEntries) in grouped {
            let fileURL = directory.appendingPathComponent(fileName)
            if let attrs = try? fm.attributesOfItem(atPath: fileURL.path),
               let size = attrs[.size] as? NSNumber,
               size.intValue >= maxDailyFileBytes {
                trimOversizedDailyFile(at: fileURL)
            }

            var payload = Data()
            for entry in dayEntries {
                guard let line = try? encoder.encode(entry) else { continue }
                payload.append(line)
                payload.append(0x0A)
            }
            guard !payload.isEmpty else { continue }

            if fm.fileExists(atPath: fileURL.path),
               let handle = try? FileHandle(forWritingTo: fileURL) {
                defer { try? handle.close() }
                do {
                    try handle.seekToEnd()
                    try handle.write(contentsOf: payload)
                } catch {
                    // 写入失败时忽略，避免影响主流程。
                }
            } else {
                try? payload.write(to: fileURL, options: .atomic)
            }
        }
    }

    /// 当单日日志文件异常膨胀达到上限时，仅保留较新一半的记录。
    nonisolated private static func trimOversizedDailyFile(at fileURL: URL) {
        guard let data = try? Data(contentsOf: fileURL),
              let text = String(data: data, encoding: .utf8) else { return }
        let lines = text.split(whereSeparator: \.isNewline)
        guard lines.count > 20 else { return }
        let kept = lines.suffix(lines.count / 2).joined(separator: "\n") + "\n"
        if let updated = kept.data(using: .utf8) {
            try? updated.write(to: fileURL, options: .atomic)
        }
    }

    nonisolated private static func readPersistedEntries(in directory: URL) -> [NeiroLogEntry] {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
            return []
        }

        let targetFiles = urls
            .filter { $0.pathExtension == dailyFileExtension }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let value = try container.decode(String.self)
            if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(value) {
                return date
            }
            if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: false).parse(value) {
                return date
            }
            if let date = (try? Date.ISO8601FormatStyle(timeZoneSeparator: .colon, includingFractionalSeconds: true).parse(value))
                ?? (try? Date.ISO8601FormatStyle(timeZoneSeparator: .colon, includingFractionalSeconds: false).parse(value)) {
                return date
            }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid ISO-8601 timestamp: \(value)")
        }
        var decoded: [NeiroLogEntry] = []
        for url in targetFiles {
            guard let data = try? Data(contentsOf: url),
                  let text = String(data: data, encoding: .utf8) else { continue }
            for line in text.split(whereSeparator: \.isNewline) {
                guard let lineData = line.data(using: .utf8),
                      let entry = try? decoder.decode(NeiroLogEntry.self, from: lineData) else { continue }
                decoded.append(entry)
            }
        }

        // 磁盘按从旧到新追加；先反转为最新在前，避免同秒或历史整秒日志被稳定排序保留成旧序。
        var merged = coalesceAndSortDescending(Array(decoded.reversed()))
        if merged.count > maxRetainedEntries {
            merged.removeLast(merged.count - maxRetainedEntries)
        }
        return merged
    }

    nonisolated private static func coalesceAndSortDescending(_ input: [NeiroLogEntry]) -> [NeiroLogEntry] {
        guard !input.isEmpty else { return [] }
        // 按时间从新到旧排序并按 ID 去重后，对短时间窗连续重复条进行合并。
        var seenIDs = Set<UUID>()
        var sortedDesc: [NeiroLogEntry] = []
        sortedDesc.reserveCapacity(input.count)
        for item in input.sorted(by: { $0.timestamp > $1.timestamp }) where seenIDs.insert(item.id).inserted {
            if let recentIdx = sortedDesc.suffix(3).firstIndex(where: {
                $0.canCoalesce(with: item, windowSeconds: coalesceWindowSeconds)
            }) {
                sortedDesc[recentIdx].repeatCount += max(1, item.repeatCount)
            } else {
                sortedDesc.append(item)
            }
        }
        return sortedDesc
    }

    private static let exportDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    private static let fileNameFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f
    }()
}
