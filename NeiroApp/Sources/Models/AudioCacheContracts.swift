import Foundation

// MARK: - 音频缓存值类型

// MARK: - 容量

/// 音频缓存容量档位，范围 100 MB 至 50 GB，默认 2000 MB。
/// 支持旧步进值向最近档位平滑迁移，以 85% 为超容清理低水位。
struct AudioCacheCapacity: Sendable, Equatable, Codable {
    /// 用户可选容量下限，与低磁盘空间阈值独立。
    static let minimumOptionBytes: Int64 = 100_000_000
    /// 最高档位字节数，须与 `optionsBytes.last` 保持一致（供 UI 与校验引用）。
    static let maximumOptionBytes: Int64 = 50_000_000_000
    /// 旧容量下界，同时用作 `AudioDiskCache` 的低磁盘空间阈值。
    static let legacyMinimumBytes: Int64 = 268_435_456
    /// `legacyMinimumBytes` 的兼容别名，不代表用户可选容量下限。
    static let minBytes: Int64 = legacyMinimumBytes
    static let defaultBytes: Int64 = 2_000_000_000
    /// 旧 256 MiB 步进遗留值上界（5 GiB），仅供遗留接受判定与迁移，不作为新档位。
    static let legacyMaxBytes: Int64 = 5_368_709_120
    /// 旧 256 MiB 步进，仅供遗留值整除判定。
    static let legacyStepBytes: Int64 = 268_435_456
    /// 按升序排列的用户可选容量档位（共 34 档，100 MB~50 GB），单位为字节。
    static let optionsBytes: [Int64] = [
        100, 200, 300, 400, 500, 600, 700, 800, 900, 1000,
        1250, 1500, 1750, 2000, 2250, 2500, 2750, 3000,
        3500, 4000, 4500, 5000,
        6000, 7000, 8000, 9000, 10000,
        12000, 15000, 20000, 25000, 30000, 40000, 50000
    ].map { $0 * 1_000_000 }
    /// 超容清理的停止比例，避免容量临界值附近反复淘汰。
    static let lowWatermarkRatio: Double = 0.85

    static let defaultCapacity = AudioCacheCapacity(bytes: defaultBytes)!

    /// 选中容量字节数，构造时保证为 `optionsBytes` 档位之一或遗留 256 MiB 步进值。
    let bytes: Int64

    /// 接受用户档位或合法旧步进值，其他输入返回 `nil`。
    /// 设置层应通过 `nearestOption` 迁移旧值后保存。
    init?(bytes: Int64) {
        guard Self.optionIndex(forBytes: bytes) != nil
                || Self.isLegacyCapacityBytes(bytes) else {
            return nil
        }
        self.bytes = bytes
    }

    /// 是否为 `optionsBytes` 档位之一。
    static func isOptionBytes(_ bytes: Int64) -> Bool {
        optionIndex(forBytes: bytes) != nil
    }

    /// 返回升序档位的索引；非档位容量返回 `nil`。
    static func optionIndex(forBytes bytes: Int64) -> Int? {
        for (i, option) in optionsBytes.enumerated() where option == bytes {
            return i
        }
        return nil
    }

    /// 将容量映射为界面档位索引，未迁移的旧值按最近档位显示。
    static func optionIndexOrDefault(forBytes bytes: Int64) -> Int {
        if let idx = optionIndex(forBytes: bytes) { return idx }
        if let idx = optionIndex(forBytes: nearestOption(to: bytes).bytes) { return idx }
        return optionIndex(forBytes: defaultBytes)!  // defaultBytes 必为档位
    }

    /// 是否满足旧容量范围及 256 MiB 步进，供设置迁移识别。
    static func isLegacyCapacityBytes(_ bytes: Int64) -> Bool {
        bytes >= legacyMinimumBytes && bytes <= legacyMaxBytes
            && (bytes - legacyMinimumBytes) % legacyStepBytes == 0
    }

    /// 返回最近容量档位，等距时取较低值，用于迁移旧设置。
    static func nearestOption(to bytes: Int64) -> AudioCacheCapacity {
        var bestIndex = 0
        let bestStart = bytes.subtractingReportingOverflow(optionsBytes[0])
        var bestDiff: Int64 = bestStart.overflow ? Int64.max : Swift.abs(bestStart.partialValue)
        for i in 1..<optionsBytes.count {
            let d = bytes.subtractingReportingOverflow(optionsBytes[i])
            let diff: Int64 = d.overflow ? Int64.max : Swift.abs(d.partialValue)
            if diff < bestDiff {
                bestDiff = diff
                bestIndex = i
            }
        }
        return AudioCacheCapacity(bytes: optionsBytes[bestIndex])!
    }

    /// 超容清理的目标字节数，按容量的 85% 向下取整。
    func lowWatermarkBytes() -> Int64 {
        // 使用整数运算向下取整，避免低水位计算中的浮点误差。
        let scaled = bytes.multipliedReportingOverflow(by: 85)
        if scaled.overflow { return Int64.max }
        return scaled.partialValue / 100
    }

    // MARK: - 编码与解码校验

    private enum CodingKeys: String, CodingKey { case bytes }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let raw = try c.decode(Int64.self, forKey: .bytes)
        guard let valid = AudioCacheCapacity(bytes: raw) else {
            throw DecodingError.dataCorruptedError(
                forKey: .bytes, in: c,
                debugDescription: "AudioCacheCapacity bytes 非法（非 27 档位且非遗留步进值）：\(raw)")
        }
        self = valid
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(bytes, forKey: .bytes)
    }
}

// MARK: - 保留期

/// 音频缓存的可选保留期限，默认三天。
///
/// `unlimited` 表示不受保留期过期淘汰（仍受容量超限淘汰，除非运行时保护）。
enum AudioCacheRetention: Sendable, Equatable, Hashable, Codable {
    case unlimited
    case days(Int)

    static let allowedDays: Set<Int> = [1, 3, 7, 14, 30, 90]

    static let defaultOption: AudioCacheRetention = .days(3)

    /// 接受白名单内天数；否则 nil。
    init?(days: Int) {
        guard Self.allowedDays.contains(days) else { return nil }
        self = .days(days)
    }

    /// 保留天数。不限期或非受支持天数返回 nil。
    var days: Int? {
        switch self {
        case .unlimited: return nil
        case .days(let d):
            return Self.allowedDays.contains(d) ? d : nil
        }
    }

    /// 是否为不限期或受支持的保留天数，供调用方拒绝直接构造的非法枚举值。
    var isValid: Bool {
        switch self {
        case .unlimited: return true
        case .days(let d): return Self.allowedDays.contains(d)
        }
    }

    // MARK: - 保留期编码

    private enum CodingKeys: String, CodingKey { case type, days }
    private static let typeUnlimited = "unlimited"
    private static let typeDays = "days"

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        switch type {
        case Self.typeUnlimited:
            self = .unlimited
        case Self.typeDays:
            let d = try c.decode(Int.self, forKey: .days)
            guard Self.allowedDays.contains(d) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .days, in: c,
                    debugDescription: "AudioCacheRetention days 非白名单：\(d)")
            }
            self = .days(d)
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .type, in: c,
                debugDescription: "AudioCacheRetention type 非法：\(type)")
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .unlimited:
            try c.encode(Self.typeUnlimited, forKey: .type)
        case .days(let d):
            // 拒绝持久化非白名单 days（如直接构造的 .days(2)）；防止非法 case 落盘。
            guard Self.allowedDays.contains(d) else {
                throw EncodingError.invalidValue(
                    self,
                    .init(codingPath: c.codingPath,
                          debugDescription: "AudioCacheRetention 拒绝持久化非白名单 days(\(d))",
                          underlyingError: nil))
            }
            try c.encode(Self.typeDays, forKey: .type)
            try c.encode(d, forKey: .days)
        }
    }
}

// MARK: - 缓存身份（跨镜像稳定）

/// 由来源作用域、作品 ID 和修剪后非空 `hash` 组成的跨镜像稳定缓存身份。
/// 主站省略 `scope` 以兼容既有清单；自建服务器与目录流通过起源域隔离，避免 `workId` 撞车或缺失时冲突。
struct AudioCacheKey: Sendable, Equatable, Hashable, Codable {
    /// 可选来源隔离作用域（主站为 nil，自建服务器形如 `"selfhosted:https://host:port"`）。
    let scope: String?
    let workId: Int
    /// 资源 hash（如 `"1614939/1895968"`）或自建流路径标识，已 trim 首尾空白，非空。
    let hash: String

    /// 主站缓存身份构造：要求 workId > 0 且 hash trim 后非空；否则返回 nil。
    init?(workId: Int, hash: String) {
        let trimmed = hash.trimmingCharacters(in: .whitespacesAndNewlines)
        guard workId > 0, !trimmed.isEmpty else { return nil }
        self.scope = nil
        self.workId = workId
        self.hash = trimmed
    }

    private init(validatedScope scope: String, workId: Int, hash: String) {
        self.scope = scope
        self.workId = workId
        self.hash = hash
    }

    /// 非主站隔离作用域身份构造：兼容无整数作品 ID 的目录流（`workId == nil` 时记 `0`），并拒收负数本地 ID。
    static func scoped(scope: String, workId: Int?, hash: String) -> AudioCacheKey? {
        let trimmedScope = scope.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedHash = hash.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedWorkId = workId ?? 0
        guard !trimmedScope.isEmpty, !trimmedHash.isEmpty, resolvedWorkId >= 0 else { return nil }
        return AudioCacheKey(validatedScope: trimmedScope, workId: resolvedWorkId, hash: trimmedHash)
    }

    /// 从音轨的作品 ID、流地址与 hash 建立缓存身份，仅支持具备区间缓存能力的音轨。
    init?(track: AudioTrack) {
        guard track.mediaRoute.supportsByteRangeCache else { return nil }
        switch track.mediaRoute {
        case .asmrOne, .external:
            guard let workId = track.workId, workId > 0,
                  let rawHash = track.hash else { return nil }
            self.init(workId: workId, hash: rawHash)
        case .selfHosted:
            guard let streamString = track.streamUrl,
                  let streamURL = URL(string: streamString),
                  let scope = Self.selfHostedScope(for: streamURL, serverID: track.selfHostedServerID),
                  let identifier = Self.selfHostedIdentifier(for: track, streamURL: streamURL),
                  let valid = Self.scoped(scope: scope, workId: track.workId, hash: identifier) else {
                return nil
            }
            self = valid
        case .local:
            return nil
        }
    }

    private static func selfHostedScope(for url: URL, serverID: UUID? = nil) -> String? {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            return nil
        }
        let port = url.port ?? (scheme == "https" ? 443 : 80)
        if let serverID {
            return "selfhosted:\(serverID.uuidString.lowercased())|\(scheme)://\(host):\(port)"
        }
        return "selfhosted:\(scheme)://\(host):\(port)"
    }

    private static func selfHostedIdentifier(for track: AudioTrack, streamURL: URL) -> String? {
        if let rawHash = track.hash?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawHash.isEmpty {
            return rawHash
        }
        let path = streamURL.path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return nil }
        if let query = streamURL.query, !query.isEmpty {
            return "\(path)?\(query)"
        }
        return path
    }

    /// 用于比较与哈希的逻辑键，不能直接作为磁盘路径。
    /// hash 与作用域可能包含路径分隔符，落盘前须由 SHA-256 等稳定散列生成文件名。
    var stableIdentifier: String {
        guard let scope, !scope.isEmpty else {
            return "\(workId)/\(hash)"
        }
        return "\(scope)/\(workId)/\(hash)"
    }

    // MARK: - 编码与解码校验

    private enum CodingKeys: String, CodingKey { case scope, workId, hash }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rawScope = try c.decodeIfPresent(String.self, forKey: .scope)
        let wid = try c.decode(Int.self, forKey: .workId)
        let raw = try c.decode(String.self, forKey: .hash)
        if let rawScope {
            guard let valid = AudioCacheKey.scoped(scope: rawScope, workId: wid, hash: raw) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .scope, in: c,
                    debugDescription: "AudioCacheKey 作用域身份非法：scope=\(rawScope) workId=\(wid)")
            }
            self = valid
        } else {
            guard let valid = AudioCacheKey(workId: wid, hash: raw) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .hash, in: c,
                    debugDescription: "AudioCacheKey 非法（workId<=0 或 hash 空白）：workId=\(wid)")
            }
            self = valid
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(scope, forKey: .scope)
        try c.encode(workId, forKey: .workId)
        try c.encode(hash, forKey: .hash)
    }
}

// MARK: - 字节区间

/// 闭字节区间 [lower, upper]（HTTP Range inclusive 语义，如 `bytes=0-1023`）。
struct ByteRange: Sendable, Equatable, Hashable, Comparable, Codable {
    let lower: Int64
    let upper: Int64

    /// lower >= 0 且 upper >= lower 才有效；否则 nil。
    init?(lower: Int64, upper: Int64) {
        guard lower >= 0, upper >= lower else { return nil }
        self.lower = lower
        self.upper = upper
    }

    /// 闭区间长度；结果超出 `Int64` 时饱和至最大值。
    var length: Int64 {
        let span = upper - lower
        return span == Int64.max ? Int64.max : span + 1
    }

    /// 是否包含某字节位置。
    func contains(_ position: Int64) -> Bool {
        lower <= position && position <= upper
    }

    /// 两区间是否相交（共享至少一个字节）。
    func overlaps(_ other: ByteRange) -> Bool {
        lower <= other.upper && other.lower <= upper
    }

    /// 合并重叠或端点相邻的区间，相离时返回 `nil`。
    /// 双向相邻采用等值判断并守卫 `Int64.max` 溢出，防止误合并有缺口区间。
    func merged(_ other: ByteRange) -> ByteRange? {
        let rightAdjacent = upper < Int64.max && other.lower == upper + 1
        let leftAdjacent = other.upper < Int64.max && lower == other.upper + 1
        guard overlaps(other) || rightAdjacent || leftAdjacent else { return nil }
        let newLower = Swift.min(lower, other.lower)
        let newUpper = Swift.max(upper, other.upper)
        return ByteRange(lower: newLower, upper: newUpper)
    }

    static func < (lhs: ByteRange, rhs: ByteRange) -> Bool {
        if lhs.lower != rhs.lower { return lhs.lower < rhs.lower }
        return lhs.upper < rhs.upper
    }

    // MARK: - 编码与解码校验

    private enum CodingKeys: String, CodingKey { case lower, upper }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let lo = try c.decode(Int64.self, forKey: .lower)
        let hi = try c.decode(Int64.self, forKey: .upper)
        guard let valid = ByteRange(lower: lo, upper: hi) else {
            throw DecodingError.dataCorruptedError(
                forKey: .upper, in: c,
                debugDescription: "ByteRange 非法（lower<0 或 upper<lower）：lower=\(lo) upper=\(hi)")
        }
        self = valid
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(lower, forKey: .lower)
        try c.encode(upper, forKey: .upper)
    }
}

// MARK: - 区间集

/// 已缓存字节的归一化区间集，用于仅请求尚未下载的缺口。
/// 构造时合并重叠与相邻区间，保证升序且互斥。
struct RangeSet: Sendable, Equatable, Hashable, Codable {
    let ranges: [ByteRange]

    /// 由任意区间列表归一化：排序后合并相交/相邻区间。
    init(_ ranges: [ByteRange]) {
        let sorted = ranges.sorted()
        var merged: [ByteRange] = []
        for r in sorted {
            if let last = merged.last, let m = last.merged(r) {
                merged[merged.count - 1] = m
            } else {
                merged.append(r)
            }
        }
        self.ranges = merged
    }

    static let empty = RangeSet([])

    var isEmpty: Bool { ranges.isEmpty }

    /// 全部区间长度之和；累加上溢钳为 Int64.max（不回绕负数）。
    var totalLength: Int64 {
        var total: Int64 = 0
        for r in ranges {
            let (sum, overflow) = total.addingReportingOverflow(r.length)
            if overflow { return Int64.max }
            total = sum
        }
        return total
    }

    /// 是否包含某字节位置。
    func contains(_ position: Int64) -> Bool {
        ranges.contains { $0.contains(position) }
    }

    /// 插入一个区间，返回新归一化区间集（原集不变，值类型语义）。
    func inserting(_ range: ByteRange) -> RangeSet {
        RangeSet(ranges + [range])
    }

    /// 与另一区间集求并集。
    func union(_ other: RangeSet) -> RangeSet {
        RangeSet(ranges + other.ranges)
    }

    /// 是否完整覆盖给定区间。
    func covers(_ range: ByteRange) -> Bool {
        // gaps 为空即全覆盖；用 gaps 实现避免单独实现覆盖逻辑导致语义漂移。
        gaps(within: range).isEmpty
    }

    /// 裁剪到 bounds 内的区间交集：每个区间与 bounds 求交，完全在 bounds 外的丢弃。
    /// 用于 Manifest 将 cachedRanges 限制到资源边界 [0, contentLength-1]。
    func clamped(to bounds: ByteRange) -> RangeSet {
        var clipped: [ByteRange] = []
        for r in ranges {
            let lo = Swift.max(r.lower, bounds.lower)
            let hi = Swift.min(r.upper, bounds.upper)
            if lo <= hi, let c = ByteRange(lower: lo, upper: hi) {
                clipped.append(c)
            }
        }
        return RangeSet(clipped)
    }

    /// 返回 `[bounds.lower, bounds.upper]` 内未覆盖的缺口区间（全覆盖返回 `[]`）。
    /// 以 `coveredToEnd` 标志收尾而非 `bounds.upper + 1` 哨兵，避免 `Int64.max` 溢出。
    func gaps(within bounds: ByteRange) -> [ByteRange] {
        var result: [ByteRange] = []
        var cursor = bounds.lower
        var coveredToEnd = false
        for r in ranges {
            if r.upper < cursor { continue }
            let effectiveLower = Swift.max(r.lower, cursor)
            if effectiveLower > cursor {
                let gapUpper = Swift.min(effectiveLower - 1, bounds.upper)
                if gapUpper >= cursor,
                   let gap = ByteRange(lower: cursor, upper: gapUpper) {
                    result.append(gap)
                }
            }
            if r.upper >= bounds.upper {
                coveredToEnd = true
                break
            }
            // r.upper < bounds.upper <= Int64.max → r.upper < Int64.max，+1 安全。
            cursor = r.upper + 1
        }
        if !coveredToEnd && cursor <= bounds.upper {
            if let gap = ByteRange(lower: cursor, upper: bounds.upper) {
                result.append(gap)
            }
        }
        return result
    }

    // MARK: - 编码与解码校验

    private enum CodingKeys: String, CodingKey { case ranges }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let raw = try c.decode([ByteRange].self, forKey: .ranges)
        self.init(raw)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(ranges, forKey: .ranges)
    }
}

// MARK: - 清单状态与 schema

/// 清单状态：部分缓存 / 完整缓存。由 Manifest.init 根据 cachedRanges 覆盖情况派生。
enum AudioCacheManifestStatus: Sendable, Equatable, Hashable, Codable {
    case partial
    case complete
}

/// 单条音频的缓存清单；构造与解码时裁剪区间并派生状态与字节数，避免信任伪造字段。
/// 仅持久化用户保留标志，播放与写入保护置于运行时，防止崩溃后条目永久无法淘汰。
struct AudioCacheManifest: Sendable, Equatable, Hashable, Codable {
    let key: AudioCacheKey
    let contentLength: Int64
    /// 已缓存区间集（已裁剪到 [0, contentLength-1]）。
    let cachedRanges: RangeSet
    let status: AudioCacheManifestStatus
    let cachedBytes: Int64
    let createdAt: Date
    /// 最近访问时间（LRU 排序原料；维护时更新）。
    let lastAccessedAt: Date
    /// 用户显式保留标志（可持久化）。运行时保护（当前播放/正在写入）不写入此字段。
    let isUserRetained: Bool

    /// 裁剪区间后派生缓存状态与字节数，不信任外部提供的完成标志。
    init(key: AudioCacheKey,
         contentLength: Int64,
         cachedRanges: RangeSet,
         createdAt: Date,
         lastAccessedAt: Date,
         isUserRetained: Bool) {
        self.key = key
        self.contentLength = contentLength
        // 长度无效时不存在可覆盖的资源边界，不能将空区间判为完整缓存。
        let bounds: ByteRange? = contentLength > 0
            ? ByteRange(lower: 0, upper: contentLength - 1)
            : nil
        let clamped = bounds.map { cachedRanges.clamped(to: $0) } ?? RangeSet.empty
        self.cachedRanges = clamped
        self.cachedBytes = clamped.totalLength
        let fullyCovered = bounds.map { clamped.covers($0) } ?? false
        self.status = fullyCovered ? .complete : .partial
        self.createdAt = createdAt
        self.lastAccessedAt = lastAccessedAt
        self.isUserRetained = isUserRetained
    }

    /// 缓存完成状态是否与资源覆盖范围一致。
    var isFullyCached: Bool { status == .complete }

    // MARK: - 编码与解码校验

    private enum CodingKeys: String, CodingKey {
        case key, contentLength, cachedRanges, createdAt, lastAccessedAt, isUserRetained
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let key = try c.decode(AudioCacheKey.self, forKey: .key)
        let contentLength = try c.decode(Int64.self, forKey: .contentLength)
        let cachedRanges = try c.decode(RangeSet.self, forKey: .cachedRanges)
        let createdAt = try c.decode(Date.self, forKey: .createdAt)
        let lastAccessedAt = try c.decode(Date.self, forKey: .lastAccessedAt)
        let isUserRetained = try c.decode(Bool.self, forKey: .isUserRetained)
        self.init(key: key,
                  contentLength: contentLength,
                  cachedRanges: cachedRanges,
                  createdAt: createdAt,
                  lastAccessedAt: lastAccessedAt,
                  isUserRetained: isUserRetained)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(key, forKey: .key)
        try c.encode(contentLength, forKey: .contentLength)
        try c.encode(cachedRanges, forKey: .cachedRanges)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encode(lastAccessedAt, forKey: .lastAccessedAt)
        try c.encode(isUserRetained, forKey: .isUserRetained)
    }
}

// MARK: - 淘汰判定

/// 缓存淘汰的触发原因，容量超限或保留期到期均可触发。
enum AudioCacheEvictionReason: Sendable, Equatable, Hashable, Codable {
    case capacityExceeded
    case retentionExpired
}

/// 根据容量、保留期和运行时保护判定单条缓存是否可淘汰。
/// 受保护条目仍记录触发原因，但不允许淘汰；批量清理和低水位调度由缓存服务处理。
struct AudioCacheEvictionDecision: Sendable, Equatable {
    let shouldEvict: Bool
    /// 触发原因集合（isProtected 条目仍记录触发态，shouldEvict=false）。
    let reasons: Set<AudioCacheEvictionReason>
    /// 运行时合成保护标志快照（当前播放 / 正在写入 / 用户保留 的并集）。
    let isProtected: Bool

    /// 汇总触发原因；受保护条目保留原因记录，但不允许淘汰。
    init(capacityExceeded: Bool, retentionExpired: Bool, isProtected: Bool) {
        var reasons: Set<AudioCacheEvictionReason> = []
        if capacityExceeded { reasons.insert(.capacityExceeded) }
        if retentionExpired { reasons.insert(.retentionExpired) }
        self.reasons = reasons
        self.isProtected = isProtected
        self.shouldEvict = !isProtected && !reasons.isEmpty
    }
}
