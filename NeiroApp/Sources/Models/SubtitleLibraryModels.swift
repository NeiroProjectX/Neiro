import Foundation
import CryptoKit

enum SubtitleLibraryPaths {
    static func directory(in applicationSupport: URL) -> URL {
        applicationSupport.appendingPathComponent("SubtitleLibrary", isDirectory: true)
    }
}

/// 目录服务标识与镜像域名解耦。
struct SubtitleWorkReference: Codable, Hashable, Sendable {
    var catalogueID: String = "asmr.one"
    let workID: Int
    let sourceID: String?
    let title: String

    var identityKey: String { SubtitleContentHash.identity([catalogueID, String(workID)]) }
}

struct SubtitleTrackContext: Codable, Hashable, Sendable {
    var catalogueID: String = "asmr.one"
    let workID: Int
    let sourceID: String?
    let relativePath: [String]
    let trackHash: String?
    let duration: Double?
    var scopeDisambiguator: String?

    var stableKey: String {
        // 带长度前缀拼接各组件，无需依赖签名 URL 或目录树下标即可保持路径边界。
        var components = [catalogueID, String(workID)] + relativePath.map(\.precomposedStringWithCanonicalMapping)
        if let scopeDisambiguator { components += ["\u{0}scope", scopeDisambiguator] }
        let identity = components.map { "\($0.utf8.count):\($0)" }.joined()
        return SubtitleContentHash.string(Data(identity.utf8))
    }

    var fileName: String { relativePath.last ?? "" }
}

enum SubtitleContentHash {
    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    static func string(_ data: Data) -> String {
        hex(SHA256.hash(data: data))
    }

    static func identity(_ components: [String]) -> String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(components.count * 24)
        for component in components {
            bytes.append(contentsOf: String(component.utf8.count).utf8)
            bytes.append(UInt8(ascii: ":"))
            bytes.append(contentsOf: component.utf8)
        }
        return hex(SHA256.hash(data: bytes))
    }

    private static func hex(_ digest: SHA256.Digest) -> String {
        var output = [UInt8](repeating: 0, count: 64)
        var index = 0
        for byte in digest {
            output[index] = hexDigits[Int(byte >> 4)]
            output[index + 1] = hexDigits[Int(byte & 0x0F)]
            index += 2
        }
        return String(decoding: output, as: UTF8.self)
    }

    static func isValid(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

struct SubtitleImportPackage: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let fileName: String
    let importedAt: Date
    let byteCount: Int64
    var diagnostics: [SubtitleImportDiagnostic] = []
    var contentHash: String?
}

struct SubtitleWorkGroup: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let packageID: String
    let scopePath: String
    let detectedSourceID: String?
    let recognitionIssue: String?
    var resolvedWork: SubtitleWorkReference?
    var isManuallyAssociated = false
    var associationIssue: String?
    /// 主站确认未收录的 RJ 标记，自动匹配跳过，重试入口可复位。
    var lookupMissed = false
}

struct SubtitleLibraryAsset: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let relativeStoragePath: String
    let byteCount: Int64
    let format: String
    var isSynchronized: Bool
    var encoding: SubtitleTextEncoding = .automatic
    var parseIssue: String?
    /// 同步字幕末行结束时间（秒）；时长守门用它对比音轨时长，旧索引与解析失败时为 nil。
    var endingSeconds: Double?
}

struct SubtitleLibraryEntry: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let packageID: String
    let groupID: String
    let assetID: String
    let originalPath: String
    let relativeTrackPath: String
    var occurrence: UInt32 = 0

    var fileName: String { (originalPath as NSString).lastPathComponent }

    static func stableID(packageID: String, originalPath: String, occurrence: UInt32 = 0) -> String {
        // 首条重复记录保持既有标识算法与原始 UTF-8 拼写。
        var components = [packageID, originalPath]
        if occurrence > 0 { components += ["\u{0}occurrence", String(occurrence)] }
        return SubtitleContentHash.identity(components)
    }
}

enum SubtitleSelection: Codable, Hashable, Sendable {
    case automatic
    case asset(String)
    case remote
    case disabled
}

struct SubtitleTrackBinding: Codable, Identifiable, Hashable, Sendable {
    var id: String { context.stableKey }
    let context: SubtitleTrackContext
    var selection: SubtitleSelection
    var offset: Double = 0
    var remoteEncoding: SubtitleTextEncoding = .automatic
    /// 从字幕库单文件详情显式绑到某条音轨的直接覆盖标记；组改绑其他作品时保留，删包或删该文件时清理。
    var isDirectAssetBinding: Bool? = nil

    var isDirectAsset: Bool { isDirectAssetBinding == true }
}

/// 统一记录压缩包来源、作品分组与用户显式选择。
struct SubtitleLibrarySnapshot: Codable, Sendable {
    var schemaVersion = 1
    var revision: UInt64 = 0
    var packages: [SubtitleImportPackage] = []
    var groups: [SubtitleWorkGroup] = []
    var assets: [SubtitleLibraryAsset] = []
    var entries: [SubtitleLibraryEntry] = []
    var bindings: [SubtitleTrackBinding] = []
    var verifiedWorks: [SubtitleWorkReference] = []
}

struct SubtitleImportDiagnostic: Codable, Hashable, Sendable {
    let path: String
    let message: String
}

struct SubtitleImportReport: Sendable {
    let packageID: String
    let fileName: String
    let addedAssets: Int
    let reusedAssets: Int
    let addedEntries: Int
    let workGroups: Int
    let synchronizedAssets: Int
    let reviewAssets: Int
    let wasAlreadyImported: Bool
    let diagnostics: [SubtitleImportDiagnostic]
    var repairedAssets: Int = 0
    var wasPartial: Bool = false
}

struct SubtitleEntryGrouping: Hashable, Sendable {
    let scopePath: String
    let sourceID: String?
    let relativeTrackPath: String
    let issue: String?
}

struct SubtitleMatchCandidate: Identifiable, Hashable, Sendable {
    var id: String { assetID }
    let assetID: String
    let entryID: String
    let fileName: String
    let relativePath: String
    let packageName: String
    let reason: String
    let isAutomaticMatch: Bool
}

struct SubtitleMatchResolution: Sendable {
    let automaticCandidate: SubtitleMatchCandidate?
    let candidates: [SubtitleMatchCandidate]
    let diagnostic: String?
}

enum SubtitleResolutionStatus: String, Sendable {
    case ready, needsAssociation, needsSelection, missingAsset, parseFailed, disabled, unavailable, none
}

struct SubtitleResolvedSelection: Sendable {
    let source: SubtitleSource?
    let diagnostic: String?
    let candidates: [SubtitleMatchCandidate]
    let offset: Double
    let status: SubtitleResolutionStatus
    let revision: UInt64
    let ruleVersion: Int
    let selection: SubtitleSelection
}

enum SubtitleSource: Hashable, Sendable {
    case remote(String, encoding: SubtitleTextEncoding = .automatic)
    case local(assetID: String, fileURL: URL, revision: UInt64, encoding: SubtitleTextEncoding = .automatic)

    var encoding: SubtitleTextEncoding {
        switch self {
        case .remote(_, let encoding), .local(_, _, _, let encoding): return encoding
        }
    }

    var cacheIdentity: String {
        switch self {
        case .remote(let url, let encoding): return "remote|\(url)|\(encoding.rawValue)"
        // 内容 SHA、解析格式和编码决定文档；全库 revision 不表示该文件内容变化。
        case .local(let id, let fileURL, _, let encoding):
            return "local|\(id)|\(fileURL.pathExtension.lowercased())|\(encoding.rawValue)"
        }
    }
}

enum SubtitleLibraryError: LocalizedError {
    case invalid(String)
    case unavailable(String)
    case missingAsset(String)

    var errorDescription: String? {
        switch self {
        case .invalid(let message), .unavailable(let message): return message
        case .missingAsset: return "字幕文件已丢失，请重新导入来源压缩包。"
        }
    }
}

// 兼容未写入新增可选设置的旧版快照。
extension SubtitleTrackContext {
    private enum CodingKeys: String, CodingKey {
        case catalogueID, workID, sourceID, relativePath, trackHash, duration, scopeDisambiguator
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        catalogueID = try values.decodeIfPresent(String.self, forKey: .catalogueID) ?? "asmr.one"
        workID = try values.decode(Int.self, forKey: .workID)
        sourceID = try values.decodeIfPresent(String.self, forKey: .sourceID)
        relativePath = try values.decode([String].self, forKey: .relativePath)
        trackHash = try values.decodeIfPresent(String.self, forKey: .trackHash)
        duration = try values.decodeIfPresent(Double.self, forKey: .duration)
        scopeDisambiguator = try values.decodeIfPresent(String.self, forKey: .scopeDisambiguator)
    }
}

extension SubtitleLibraryAsset {
    private enum CodingKeys: String, CodingKey {
        case id, relativeStoragePath, byteCount, format, isSynchronized, encoding, parseIssue, endingSeconds
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        relativeStoragePath = try values.decode(String.self, forKey: .relativeStoragePath)
        byteCount = try values.decode(Int64.self, forKey: .byteCount)
        format = try values.decode(String.self, forKey: .format)
        isSynchronized = try values.decode(Bool.self, forKey: .isSynchronized)
        encoding = try values.decodeIfPresent(SubtitleTextEncoding.self, forKey: .encoding) ?? .automatic
        parseIssue = try values.decodeIfPresent(String.self, forKey: .parseIssue)
        endingSeconds = try values.decodeIfPresent(Double.self, forKey: .endingSeconds)
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id)
        try values.encode(relativeStoragePath, forKey: .relativeStoragePath)
        try values.encode(byteCount, forKey: .byteCount)
        try values.encode(format, forKey: .format)
        try values.encode(isSynchronized, forKey: .isSynchronized)
        try values.encode(encoding, forKey: .encoding)
        try values.encodeIfPresent(parseIssue, forKey: .parseIssue)
        if let endingSeconds { try values.encode(endingSeconds, forKey: .endingSeconds) }
    }
}

extension SubtitleTrackBinding {
    private enum CodingKeys: String, CodingKey {
        case context, selection, offset, remoteEncoding, isDirectAssetBinding
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        context = try values.decode(SubtitleTrackContext.self, forKey: .context)
        selection = try values.decode(SubtitleSelection.self, forKey: .selection)
        offset = try values.decodeIfPresent(Double.self, forKey: .offset) ?? 0
        remoteEncoding = try values.decodeIfPresent(SubtitleTextEncoding.self, forKey: .remoteEncoding) ?? .automatic
        isDirectAssetBinding = try values.decodeIfPresent(Bool.self, forKey: .isDirectAssetBinding)
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(context, forKey: .context)
        try values.encode(selection, forKey: .selection)
        try values.encode(offset, forKey: .offset)
        try values.encode(remoteEncoding, forKey: .remoteEncoding)
        if let isDirectAssetBinding {
            try values.encode(isDirectAssetBinding, forKey: .isDirectAssetBinding)
        }
    }
}

extension SubtitleLibraryEntry {
    private enum CodingKeys: String, CodingKey {
        case id, packageID, groupID, assetID, originalPath, relativeTrackPath, occurrence
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        packageID = try values.decode(String.self, forKey: .packageID)
        groupID = try values.decode(String.self, forKey: .groupID)
        assetID = try values.decode(String.self, forKey: .assetID)
        originalPath = try values.decode(String.self, forKey: .originalPath)
        relativeTrackPath = try values.decode(String.self, forKey: .relativeTrackPath)
        occurrence = try values.decodeIfPresent(UInt32.self, forKey: .occurrence) ?? 0
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id)
        try values.encode(packageID, forKey: .packageID)
        try values.encode(groupID, forKey: .groupID)
        try values.encode(assetID, forKey: .assetID)
        try values.encode(originalPath, forKey: .originalPath)
        try values.encode(relativeTrackPath, forKey: .relativeTrackPath)
        // 默认不写入 occurrence=0，控制单条目索引体积并兼容旧版结构。
        if occurrence != 0 { try values.encode(occurrence, forKey: .occurrence) }
    }
}

extension SubtitleImportPackage {
    private enum CodingKeys: String, CodingKey { case id, fileName, importedAt, byteCount, diagnostics, contentHash }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        fileName = try values.decode(String.self, forKey: .fileName)
        importedAt = try values.decode(Date.self, forKey: .importedAt)
        byteCount = try values.decode(Int64.self, forKey: .byteCount)
        diagnostics = try values.decodeIfPresent([SubtitleImportDiagnostic].self, forKey: .diagnostics) ?? []
        contentHash = try values.decodeIfPresent(String.self, forKey: .contentHash)
    }
}

extension SubtitleWorkGroup {
    private enum CodingKeys: String, CodingKey {
        case id, packageID, scopePath, detectedSourceID, recognitionIssue, resolvedWork
        case isManuallyAssociated, associationIssue, lookupMissed
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        packageID = try values.decode(String.self, forKey: .packageID)
        scopePath = try values.decode(String.self, forKey: .scopePath)
        detectedSourceID = try values.decodeIfPresent(String.self, forKey: .detectedSourceID)
        recognitionIssue = try values.decodeIfPresent(String.self, forKey: .recognitionIssue)
        resolvedWork = try values.decodeIfPresent(SubtitleWorkReference.self, forKey: .resolvedWork)
        isManuallyAssociated = try values.decodeIfPresent(Bool.self, forKey: .isManuallyAssociated) ?? false
        associationIssue = try values.decodeIfPresent(String.self, forKey: .associationIssue)
        lookupMissed = try values.decodeIfPresent(Bool.self, forKey: .lookupMissed) ?? false
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id)
        try values.encode(packageID, forKey: .packageID)
        try values.encode(scopePath, forKey: .scopePath)
        try values.encodeIfPresent(detectedSourceID, forKey: .detectedSourceID)
        try values.encodeIfPresent(recognitionIssue, forKey: .recognitionIssue)
        try values.encodeIfPresent(resolvedWork, forKey: .resolvedWork)
        try values.encode(isManuallyAssociated, forKey: .isManuallyAssociated)
        try values.encodeIfPresent(associationIssue, forKey: .associationIssue)
        if lookupMissed { try values.encode(true, forKey: .lookupMissed) }
    }
}

extension SubtitleLibrarySnapshot {
    private enum CodingKeys: String, CodingKey {
        case schemaVersion, revision, packages, groups, assets, entries, bindings, verifiedWorks
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try values.decode(Int.self, forKey: .schemaVersion)
        revision = try values.decode(UInt64.self, forKey: .revision)
        packages = try values.decode([SubtitleImportPackage].self, forKey: .packages)
        groups = try values.decode([SubtitleWorkGroup].self, forKey: .groups)
        assets = try values.decode([SubtitleLibraryAsset].self, forKey: .assets)
        entries = try values.decode([SubtitleLibraryEntry].self, forKey: .entries)
        bindings = try values.decode([SubtitleTrackBinding].self, forKey: .bindings)
        verifiedWorks = try values.decodeIfPresent([SubtitleWorkReference].self, forKey: .verifiedWorks) ?? []
    }
}
