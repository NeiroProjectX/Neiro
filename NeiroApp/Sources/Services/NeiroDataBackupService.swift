import Foundation
import CryptoKit
import Compression
import CoreFoundation
import UIKit
import SwiftUI

// MARK: - 全量单机数据迁移箱 (.neiro 本地无损备份与归档)

/// 备份信封清单，记录备份元数据与校验和。
struct NeiroBackupManifest: Codable, Sendable {
    let version: Int
    let appVersion: String
    let createdAt: Date
    let bookmarkCount: Int
    let sessionCount: Int
    let historyCount: Int
    let checkpointCount: Int
    let hasCustomCover: Bool
    let checksumSHA256: String

    enum CodingKeys: String, CodingKey {
        case version
        case appVersion
        case createdAt
        case bookmarkCount
        case sessionCount
        case historyCount
        case checkpointCount
        case hasCustomCover
        case checksumSHA256
    }

    init(version: Int = 2,
         appVersion: String = "1.0",
         createdAt: Date = Date(),
         bookmarkCount: Int,
         sessionCount: Int,
         historyCount: Int,
         checkpointCount: Int = 0,
         hasCustomCover: Bool,
         checksumSHA256: String) {
        self.version = version
        self.appVersion = appVersion
        self.createdAt = createdAt
        self.bookmarkCount = bookmarkCount
        self.sessionCount = sessionCount
        self.historyCount = historyCount
        self.checkpointCount = checkpointCount
        self.hasCustomCover = hasCustomCover
        self.checksumSHA256 = checksumSHA256
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.version = try container.decode(Int.self, forKey: .version)
        self.appVersion = try container.decode(String.self, forKey: .appVersion)
        self.createdAt = try container.decode(Date.self, forKey: .createdAt)
        self.bookmarkCount = try container.decode(Int.self, forKey: .bookmarkCount)
        self.sessionCount = try container.decode(Int.self, forKey: .sessionCount)
        self.historyCount = try container.decode(Int.self, forKey: .historyCount)
        // V1 备份清单不含 checkpointCount 字段，缺省回落为 0。
        self.checkpointCount = try container.decodeIfPresent(Int.self, forKey: .checkpointCount) ?? 0
        self.hasCustomCover = try container.decode(Bool.self, forKey: .hasCustomCover)
        self.checksumSHA256 = try container.decode(String.self, forKey: .checksumSHA256)
    }
}

/// 强类型偏好值，避免通过字符串拼接序列化导致 Bool/数值字符串类型丢失。
enum BackupPreferenceValue: Codable, Equatable, Sendable {
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case stringArray([String])
    case data(Data)
}

/// 历史会话备份记录
struct BackupSessionRecord: Codable, Sendable {
    let sessionID: String
    let workID: Int
    let trackHash: String?
    let trackTitle: String
    let startedAt: Date
    let endedAt: Date?
    let listenSeconds: Double
    let isClosed: Bool
    let revision: Int
    let createdAt: Date
    let updatedAt: Date
    let workTitle: String
    let circleName: String
    let sourceID: String
    let lastActiveAt: Date
    let trackCount: Int
    let completed: Bool
    let statisticalDay: String
    let artworkURL: String

    init(sessionID: String,
         workID: Int,
         trackHash: String?,
         trackTitle: String,
         startedAt: Date,
         endedAt: Date?,
         listenSeconds: Double,
         isClosed: Bool,
         revision: Int,
         createdAt: Date,
         updatedAt: Date,
         workTitle: String,
         circleName: String,
         sourceID: String,
         lastActiveAt: Date,
         trackCount: Int,
         completed: Bool,
         statisticalDay: String,
         artworkURL: String) {
        self.sessionID = sessionID
        self.workID = workID
        self.trackHash = trackHash
        self.trackTitle = trackTitle
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.listenSeconds = listenSeconds
        self.isClosed = isClosed
        self.revision = revision
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.workTitle = workTitle
        self.circleName = circleName
        self.sourceID = sourceID
        self.lastActiveAt = lastActiveAt
        self.trackCount = trackCount
        self.completed = completed
        self.statisticalDay = statisticalDay
        self.artworkURL = artworkURL
    }

    init(from record: ListeningSessionRecord) {
        self.sessionID = record.sessionID
        self.workID = record.workID
        self.trackHash = record.trackHash
        self.trackTitle = record.trackTitle
        self.startedAt = record.startedAt
        self.endedAt = record.endedAt
        self.listenSeconds = record.listenSeconds
        self.isClosed = record.isClosed
        self.revision = record.revision
        self.createdAt = record.createdAt
        self.updatedAt = record.updatedAt
        self.workTitle = record.workTitle
        self.circleName = record.circleName
        self.sourceID = record.sourceID
        self.lastActiveAt = record.lastActiveAt
        self.trackCount = record.trackCount
        self.completed = record.completed
        self.statisticalDay = record.statisticalDay
        self.artworkURL = record.artworkURL
    }
}

/// 历史记录备份模型
struct BackupHistoryRecord: Codable, Sendable {
    let workID: Int
    let totalListenSeconds: Double
    let playCount: Int
    let lastTrackHash: String?
    let lastTrackTitle: String
    let lastPosition: Double
    let lastDuration: Double
    let lastPlayedAt: Date
    let workTitle: String
    let circleName: String
    let sourceID: String
    let queueIndex: Int
    let queueCount: Int
    let completed: Bool
    let createdAt: Date
    let updatedAt: Date

    init(from record: WorkPlaybackHistoryRecord) {
        self.workID = record.workID
        self.totalListenSeconds = record.totalListenSeconds
        self.playCount = record.playCount
        self.lastTrackHash = record.lastTrackHash
        self.lastTrackTitle = record.lastTrackTitle
        self.lastPosition = record.lastPosition
        self.lastDuration = record.lastDuration
        self.lastPlayedAt = record.lastPlayedAt
        self.workTitle = record.workTitle
        self.circleName = record.circleName
        self.sourceID = record.sourceID
        self.queueIndex = record.queueIndex
        self.queueCount = record.queueCount
        self.completed = record.completed
        self.createdAt = record.createdAt
        self.updatedAt = record.updatedAt
    }
}

/// 精确播放断点备份模型
struct BackupCheckpointRecord: Codable, Sendable {
    let workID: Int
    let trackHash: String
    let trackTitle: String
    let position: Double
    let duration: Double
    let queueIndex: Int
    let revision: Int

    init(workID: Int,
         trackHash: String,
         trackTitle: String,
         position: Double,
         duration: Double,
         queueIndex: Int,
         revision: Int) {
        self.workID = workID
        self.trackHash = trackHash
        self.trackTitle = trackTitle
        self.position = position
        self.duration = duration
        self.queueIndex = queueIndex
        self.revision = revision
    }

    init(from snap: PlaybackCheckpointSnapshot) {
        self.workID = snap.workID
        self.trackHash = snap.trackHash
        self.trackTitle = snap.trackTitle
        self.position = snap.position
        self.duration = snap.duration
        self.queueIndex = snap.queueIndex
        self.revision = snap.revision
    }
}

/// 备份有效负载 (V2)
struct NeiroBackupPayload: Codable, Sendable {
    let bookmarks: [SoundBookmark]
    let sessions: [BackupSessionRecord]
    let histories: [BackupHistoryRecord]
    var checkpoints: [BackupCheckpointRecord]? = nil
    var audioEffectsData: Data? = nil
    var blocklistData: Data? = nil
    var footprints: [Work]? = nil
    let customCoverJPEGData: Data?
    let preferences: [String: String]
    var typedPreferences: [String: BackupPreferenceValue]? = nil
}

/// 完整的 .neiro 归档信封
struct NeiroBackupEnvelope: Codable, Sendable {
    let manifest: NeiroBackupManifest
    let payload: NeiroBackupPayload
}

/// 备份与迁移结果报告
struct NeiroBackupResult: Sendable {
    let fileURL: URL
    let manifest: NeiroBackupManifest
    let fileSize: Int64
}

struct NeiroRestoreResult: Sendable {
    let restoredBookmarks: Int
    let restoredSessions: Int
    let restoredHistories: Int
    let restoredCheckpoints: Int
    let restoredPreferences: Int
    let hasCustomCover: Bool
}

enum NeiroBackupError: LocalizedError {
    case dataCorrupted(String)
    case checksumMismatch
    case unsupportedVersion(Int)
    case decompressionFailed
    case exportFailed(String)

    var errorDescription: String? {
        switch self {
        case .dataCorrupted(let reason):
            return "备份数据已损坏：\(reason)"
        case .checksumMismatch:
            return "校验和比对失败，文件可能不完整或遭篡改"
        case .unsupportedVersion(let v):
            return "不受支持的备份版本号：\(v)"
        case .decompressionFailed:
            return "解压缩备份包失败"
        case .exportFailed(let reason):
            return "生成备份失败：\(reason)"
        }
    }
}

// MARK: - 备份与恢复服务

@MainActor
final class NeiroDataBackupService {
    static let shared = NeiroDataBackupService()

    /// 压缩输入体积上限（32 MB），防止恶意或异常大文件直接占满内存。
    nonisolated static let maxCompressedBytes = 32 * 1024 * 1024
    /// 解压输出体积上限（64 MB），用于阻断 zlib 炸弹。
    nonisolated static let maxDecompressedBytes = 64 * 1024 * 1024

    /// 支持迁移的偏好键列表（与各设置存储的实际 UserDefaults 键一一对齐）。
    static let exportedPreferenceKeys: [String] = [
        "showRankingEntryOnHome",
        "showBlindBoxEntryOnHome",
        "blurContentInAppSwitcher",
        "neiro.player.showInlineSubtitle",
        "mergeWorkMultiEditions",
        LanguagePreference.storageKey,
        AppearanceSettings.modeKey,
        AppearanceSettings.accentKey,
        AppearanceSettings.customRGBKey,
        AudioCacheSettings.capacityKey,
        AudioCacheSettings.retentionKey,
        "neiro.relatedWorks.showSimilar",
        "neiro.relatedWorks.showCircle",
        "neiro.relatedWorks.showVoiceActor",
        RelatedWorksDisplaySettings.showSeriesTimelineKey,
        "neiro.resumePrompt.askOnEnterWork",
        PlayerPreferencesKeys.pagingEnabled,
        PlayerPreferencesKeys.pageOrder,
        PlayerPreferencesKeys.disabledPages,
        AudioPlayerService.lockScreenDisguiseStorageKey,
        "neiro.privacy.disguiseTitle",
        "neiro.privacy.disguiseArtist",
        "neiro.privacy.disguiseAlbum",
        TrackSelectionPolicy.audioFormatOrderStorageKey,
        TrackSelectionPolicy.preferNoSoundEffectsStorageKey,
        TrackSelectionPolicy.preferLossyFormatsStorageKey,
        APIClient.pureOfflineModeKey
    ]

    /// 旧版字符串偏好回退解码时必须保持为 String 的键，避免纯数字标题被误转为整数。
    private static let stringOnlyPreferenceKeys: Set<String> = [
        LanguagePreference.storageKey,
        AppearanceSettings.modeKey,
        AppearanceSettings.accentKey,
        PlayerPreferencesKeys.pageOrder,
        PlayerPreferencesKeys.disabledPages,
        "neiro.privacy.disguiseTitle",
        "neiro.privacy.disguiseArtist",
        "neiro.privacy.disguiseAlbum",
        TrackSelectionPolicy.audioFormatOrderStorageKey
    ]

    /// 旧版字符串偏好回退解码时的布尔开关键（旧版 `"1"`/`"0"` 需还原为真实 Bool）。
    private static let boolPreferenceKeys: Set<String> = [
        "showRankingEntryOnHome",
        "showBlindBoxEntryOnHome",
        "blurContentInAppSwitcher",
        "neiro.player.showInlineSubtitle",
        "mergeWorkMultiEditions",
        "neiro.relatedWorks.showSimilar",
        "neiro.relatedWorks.showCircle",
        "neiro.relatedWorks.showVoiceActor",
        RelatedWorksDisplaySettings.showSeriesTimelineKey,
        "neiro.resumePrompt.askOnEnterWork",
        PlayerPreferencesKeys.pagingEnabled,
        AudioPlayerService.lockScreenDisguiseStorageKey,
        TrackSelectionPolicy.preferNoSoundEffectsStorageKey,
        TrackSelectionPolicy.preferLossyFormatsStorageKey,
        APIClient.pureOfflineModeKey
    ]

    private let jsonEncoder: JSONEncoder = {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.sortedKeys]
        return enc
    }()

    private let jsonDecoder: JSONDecoder = {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return dec
    }()

    // MARK: - 强类型偏好编解码

    /// 将 UserDefaults 原始值无损转换为强类型偏好枚举，正确区分 CFBoolean 与数值。
    nonisolated static func encodePreferenceValue(_ rawValue: Any) -> BackupPreferenceValue? {
        if let str = rawValue as? String {
            return .string(str)
        }
        if let data = rawValue as? Data {
            return .data(data)
        }
        if let arr = rawValue as? [String] {
            return .stringArray(arr)
        }
        if let number = rawValue as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return .bool(number.boolValue)
            }
            let typeChar = String(cString: number.objCType)
            if typeChar == "f" || typeChar == "d" {
                return .double(number.doubleValue)
            }
            return .int(number.int64Value)
        }
        if let b = rawValue as? Bool {
            return .bool(b)
        }
        if let i = rawValue as? Int {
            return .int(Int64(i))
        }
        if let i64 = rawValue as? Int64 {
            return .int(i64)
        }
        if let d = rawValue as? Double {
            return .double(d)
        }
        return nil
    }

    /// 将强类型偏好值写回目标 UserDefaults。
    nonisolated static func writePreferenceValue(_ value: BackupPreferenceValue,
                                                 forKey key: String,
                                                 to defaults: UserDefaults = .standard) {
        switch value {
        case .bool(let v):
            defaults.set(v, forKey: key)
        case .int(let v):
            defaults.set(v, forKey: key)
        case .double(let v):
            defaults.set(v, forKey: key)
        case .string(let v):
            defaults.set(v, forKey: key)
        case .stringArray(let v):
            defaults.set(v, forKey: key)
        case .data(let v):
            defaults.set(v, forKey: key)
        }
    }

    /// 从指定 UserDefaults 导出偏好集合（同时生成强类型表与兼容旧版的字符串表）。
    static func collectPreferences(
        from defaults: UserDefaults = .standard,
        keys: [String] = exportedPreferenceKeys
    ) -> (legacy: [String: String], typed: [String: BackupPreferenceValue]) {
        var legacy: [String: String] = [:]
        var typed: [String: BackupPreferenceValue] = [:]
        for key in keys {
            guard let raw = defaults.object(forKey: key) else { continue }
            if let encoded = encodePreferenceValue(raw) {
                typed[key] = encoded
                switch encoded {
                case .bool(let v):
                    legacy[key] = v ? "true" : "false"
                case .int(let v):
                    legacy[key] = "\(v)"
                case .double(let v):
                    legacy[key] = "\(v)"
                case .string(let v):
                    legacy[key] = v
                case .stringArray, .data:
                    break
                }
            } else {
                legacy[key] = "\(raw)"
            }
        }
        return (legacy, typed)
    }

    /// 将备份偏好还原到目标 UserDefaults；优先使用 `typedPreferences`，缺省时安全兼容旧版字符串字典。
    @discardableResult
    static func applyRestoredPreferences(
        typed: [String: BackupPreferenceValue]?,
        legacy: [String: String],
        to defaults: UserDefaults = .standard
    ) -> Int {
        if let typed {
            var count = 0
            for (key, value) in typed {
                writePreferenceValue(value, forKey: key, to: defaults)
                count += 1
            }
            return count
        }

        var count = 0
        for (key, raw) in legacy {
            if stringOnlyPreferenceKeys.contains(key) {
                defaults.set(raw, forKey: key)
            } else if boolPreferenceKeys.contains(key) {
                if raw == "true" || raw == "1" {
                    defaults.set(true, forKey: key)
                } else if raw == "false" || raw == "0" {
                    defaults.set(false, forKey: key)
                } else {
                    defaults.set(raw, forKey: key)
                }
            } else if raw == "true" {
                defaults.set(true, forKey: key)
            } else if raw == "false" {
                defaults.set(false, forKey: key)
            } else if let intVal = Int64(raw) {
                defaults.set(intVal, forKey: key)
            } else if let doubleVal = Double(raw) {
                defaults.set(doubleVal, forKey: key)
            } else {
                defaults.set(raw, forKey: key)
            }
            count += 1
        }
        return count
    }

    /// 还原偏好后同步刷新已常驻内存的单例设置状态。
    private static func reloadInMemorySettings(from defaults: UserDefaults = .standard) {
        if let modeRaw = defaults.string(forKey: AppearanceSettings.modeKey),
           let mode = AppColorMode(rawValue: modeRaw) {
            AppearanceSettings.shared.setMode(mode)
        }
        if let number = defaults.object(forKey: AppearanceSettings.customRGBKey) as? NSNumber,
           CFGetTypeID(number) != CFBooleanGetTypeID() {
            let value = number.int64Value
            if value >= 0 && value <= 0xFFFFFF {
                AppearanceSettings.shared.setCustomRGB(UInt32(value))
            }
        }
        if let accentRaw = defaults.string(forKey: AppearanceSettings.accentKey),
           let accent = AppAccent.restored(from: accentRaw) {
            AppearanceSettings.shared.setAccent(accent)
        }
        if let langRaw = defaults.string(forKey: LanguagePreference.storageKey),
           let choice = LanguagePreference.Choice(rawValue: langRaw) {
            LanguagePreference.shared.choice = choice
        }
        AudioPlayerService.shared.triggerDisguiseRefresh()
    }

    // MARK: - 安全解压与校验辅助

    /// 流式解压 `.zlib` 负载并在超出 `maxBytes` 时立即中止，防止解压炸弹导致内存耗尽。
    nonisolated static func decompressZlib(_ data: Data, maxBytes: Int = maxDecompressedBytes) throws -> Data {
        guard !data.isEmpty else {
            throw NeiroBackupError.decompressionFailed
        }
        var output = Data()
        do {
            let filter = try OutputFilter(.decompress, using: .zlib) { chunk in
                guard let chunk, !chunk.isEmpty else { return }
                if output.count + chunk.count > maxBytes {
                    throw NeiroBackupError.dataCorrupted("备份文件解压体积超过安全上限")
                }
                output.append(chunk)
            }
            let sliceSize = 4096
            var offset = 0
            while offset < data.count {
                let end = min(offset + sliceSize, data.count)
                try filter.write(data.subdata(in: offset..<end))
                offset = end
            }
            try filter.finalize()
            return output
        } catch let backupError as NeiroBackupError {
            throw backupError
        } catch {
            throw NeiroBackupError.decompressionFailed
        }
    }

    /// 从顶层 JSON 对象中提取指定键对应的原始字节切片，用于无损比对 payload SHA-256。
    nonisolated static func extractTopLevelJSONValue(named targetKey: String, from data: Data) -> Data? {
        let bytes = Array(data)
        let count = bytes.count
        var index = 0

        func skipWhitespace() {
            while index < count {
                let b = bytes[index]
                if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
                    index += 1
                } else {
                    break
                }
            }
        }

        func readStringRange() -> Range<Int>? {
            guard index < count, bytes[index] == 0x22 else { return nil }
            let start = index
            index += 1
            while index < count {
                let b = bytes[index]
                if b == 0x5C {
                    index += 2
                    continue
                }
                if b == 0x22 {
                    index += 1
                    return start..<index
                }
                index += 1
            }
            return nil
        }

        func skipValue() -> Range<Int>? {
            skipWhitespace()
            guard index < count else { return nil }
            let start = index
            let first = bytes[index]
            if first == 0x22 {
                return readStringRange()
            }
            if first == 0x7B || first == 0x5B {
                var depth = 0
                while index < count {
                    let b = bytes[index]
                    if b == 0x22 {
                        guard readStringRange() != nil else { return nil }
                        continue
                    }
                    if b == 0x7B || b == 0x5B {
                        depth += 1
                    } else if b == 0x7D || b == 0x5D {
                        depth -= 1
                        if depth == 0 {
                            index += 1
                            return start..<index
                        }
                    }
                    index += 1
                }
                return nil
            }
            while index < count {
                let b = bytes[index]
                if b == 0x2C || b == 0x7D || b == 0x5D || b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
                    break
                }
                index += 1
            }
            return index > start ? start..<index : nil
        }

        skipWhitespace()
        guard index < count, bytes[index] == 0x7B else { return nil }
        index += 1

        while index < count {
            skipWhitespace()
            if index < count, bytes[index] == 0x7D { return nil }
            guard let keyRange = readStringRange() else { return nil }
            let decodedKey = try? JSONDecoder().decode(String.self, from: Data(bytes[keyRange]))
            skipWhitespace()
            guard index < count, bytes[index] == 0x3A else { return nil }
            index += 1
            guard let valueRange = skipValue() else { return nil }
            if decodedKey == targetKey {
                return Data(bytes[valueRange])
            }
            skipWhitespace()
            guard index < count else { return nil }
            if bytes[index] == 0x2C {
                index += 1
                continue
            }
            if bytes[index] == 0x7D {
                return nil
            }
            return nil
        }
        return nil
    }

    nonisolated private static func sha256Hex(of data: Data) -> String {
        let hash = SHA256.hash(data: data)
        return hash.compactMap { String(format: "%02x", $0) }.joined()
    }

    // MARK: - 导出备份包 (.neiro)

    /// 生成全量高压缩无损单机备份包，返回目标文件 URL。
    func createBackup(persistenceStore: PlaybackPersistenceStore?) async throws -> NeiroBackupResult {
        // 1. 胶囊打点库
        let bookmarks = SoundBookmarkStore.shared.bookmarks

        // 2. 历史收听记录与会话
        let sessions: [BackupSessionRecord]
        let histories: [BackupHistoryRecord]
        let checkpoints: [BackupCheckpointRecord]
        if let store = persistenceStore {
            let rawSessions = await store.fetchRecentSessions(limit: 50000)
            sessions = rawSessions.map { BackupSessionRecord(from: $0) }

            let rawHistories = await store.fetchRecentHistories(limit: 50000)
            histories = rawHistories.map { BackupHistoryRecord(from: $0) }

            let rawCheckpoints = await store.fetchRecentCheckpoints(limit: 10000)
            checkpoints = rawCheckpoints.map { BackupCheckpointRecord(from: $0) }
        } else {
            sessions = []
            histories = []
            checkpoints = []
        }

        // 3. 自定义伪装封面
        let customCoverData = DisguiseCoverStore.loadCustomCover()?.jpegData(compressionQuality: 0.9)

        // 4. 音效预设数据 (AudioEffectsSettingsStore)
        let audioEffectsData = UserDefaults.standard.data(forKey: AudioEffectsSettingsStore.defaultKey)

        // 5. 屏蔽名单数据 (BlocklistStore)
        let blocklistData = UserDefaults.standard.data(forKey: BlocklistStore.defaultKey)

        // 6. 试听历史足迹 (FootprintsStore)
        let footprints = FootprintsStore.shared.footprints

        // 7. 个性化设置与偏好（强类型无损序列化 + 旧版字符串兼容表）
        let collectedPrefs = Self.collectPreferences(from: .standard)

        let payload = NeiroBackupPayload(
            bookmarks: bookmarks,
            sessions: sessions,
            histories: histories,
            checkpoints: checkpoints,
            audioEffectsData: audioEffectsData,
            blocklistData: blocklistData,
            footprints: footprints,
            customCoverJPEGData: customCoverData,
            preferences: collectedPrefs.legacy,
            typedPreferences: collectedPrefs.typed
        )

        // 8. 编码有效负载并计算 SHA-256 校验和
        let payloadData = try jsonEncoder.encode(payload)
        let checksumSHA256 = Self.sha256Hex(of: payloadData)

        let manifest = NeiroBackupManifest(
            version: 2,
            appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0",
            createdAt: Date(),
            bookmarkCount: bookmarks.count,
            sessionCount: sessions.count,
            historyCount: histories.count,
            checkpointCount: checkpoints.count,
            hasCustomCover: customCoverData != nil,
            checksumSHA256: checksumSHA256
        )

        let envelope = NeiroBackupEnvelope(manifest: manifest, payload: payload)
        let envelopeData = try jsonEncoder.encode(envelope)

        // 9. 轻量高压缩 (.zlib)
        guard let compressed = try? (envelopeData as NSData).compressed(using: .zlib) as Data else {
            throw NeiroBackupError.exportFailed("数据压缩失败")
        }

        // 10. 保存为 .neiro 单文件
        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyyMMdd_HHmmss"
        let timestamp = dateFormatter.string(from: manifest.createdAt)
        let fileName = "Neiro_Backup_\(timestamp).neiro"
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)

        try compressed.write(to: tempURL, options: .atomic)

        let fileSize = (try? FileManager.default.attributesOfItem(atPath: tempURL.path)[.size] as? Int64) ?? Int64(compressed.count)

        return NeiroBackupResult(fileURL: tempURL, manifest: manifest, fileSize: fileSize)
    }

    // MARK: - 无损恢复与导入

    /// 从本地 .neiro 文件中解码并还原单机备份数据。
    func restore(from fileURL: URL, persistenceStore: PlaybackPersistenceStore?) async throws -> NeiroRestoreResult {
        if let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
           let size = attrs[.size] as? NSNumber,
           size.intValue > Self.maxCompressedBytes {
            throw NeiroBackupError.dataCorrupted("备份文件体积超过安全上限")
        }
        let rawData = try Data(contentsOf: fileURL)
        guard rawData.count <= Self.maxCompressedBytes else {
            throw NeiroBackupError.dataCorrupted("备份文件体积超过安全上限")
        }

        // 1. 流式解压缩（带体积上限保护）
        let decompressedData = try Self.decompressZlib(rawData, maxBytes: Self.maxDecompressedBytes)

        // 2. 解码信封
        let envelope = try jsonDecoder.decode(NeiroBackupEnvelope.self, from: decompressedData)
        guard envelope.manifest.version <= 2 else {
            throw NeiroBackupError.unsupportedVersion(envelope.manifest.version)
        }

        // 3. 校验 SHA-256 完整性（优先校验原始 payload 字节切片，再回落重编码校验以兼容格式化差异）
        let expectedChecksum = envelope.manifest.checksumSHA256
        let rawPayloadMatches: Bool
        if let rawPayloadData = Self.extractTopLevelJSONValue(named: "payload", from: decompressedData) {
            rawPayloadMatches = Self.sha256Hex(of: rawPayloadData) == expectedChecksum
        } else {
            rawPayloadMatches = false
        }
        if !rawPayloadMatches {
            let reencodedPayload = try jsonEncoder.encode(envelope.payload)
            guard Self.sha256Hex(of: reencodedPayload) == expectedChecksum else {
                throw NeiroBackupError.checksumMismatch
            }
        }

        let payload = envelope.payload

        // 4. 批量还原打点胶囊库（单次落盘）
        let restoredBookmarksCount = SoundBookmarkStore.shared.mergeRestored(payload.bookmarks)

        // 5. 还原音效设置并通知音频管线热更新
        if let fxData = payload.audioEffectsData {
            UserDefaults.standard.set(fxData, forKey: AudioEffectsSettingsStore.defaultKey)
            AudioPlayerService.shared.audioEffects.reloadFromStore()
        }

        // 6. 还原屏蔽名单并热更新
        if let blData = payload.blocklistData {
            UserDefaults.standard.set(blData, forKey: BlocklistStore.defaultKey)
            BlocklistStore.shared.reloadFromDefaults()
        }

        // 7. 还原试听历史并热更新
        if let fp = payload.footprints, !fp.isEmpty {
            FootprintsStore.shared.restoreFootprints(fp)
        }

        // 8. 还原自定义封面
        if let coverData = payload.customCoverJPEGData, let img = UIImage(data: coverData) {
            DisguiseCoverStore.saveCustomCover(img)
        }

        // 9. 还原偏好设置并热更新内存单例
        let restoredPrefsCount = Self.applyRestoredPreferences(
            typed: payload.typedPreferences,
            legacy: payload.preferences,
            to: .standard
        )
        Self.reloadInMemorySettings(from: .standard)

        // 10. 批量还原收听历史、会话与精确播放断点（绕过旧墓碑，按实际提交量计数）
        var restoredSessionsCount = 0
        var restoredHistoriesCount = 0
        var restoredCheckpointsCount = 0
        if let store = persistenceStore {
            let historyItems: [PlaybackPersistenceStore.RestoredHistoryItem] = payload.histories.map { h in
                let snapshot = PlaybackHistorySnapshot(
                    workID: h.workID,
                    trackHash: h.lastTrackHash,
                    trackTitle: h.lastTrackTitle,
                    position: h.lastPosition,
                    duration: h.lastDuration,
                    playedAt: h.lastPlayedAt,
                    workTitle: h.workTitle,
                    circleName: h.circleName,
                    sourceID: h.sourceID,
                    artworkURL: "",
                    queueIndex: h.queueIndex,
                    queueCount: h.queueCount,
                    completed: h.completed,
                    totalListenSeconds: h.totalListenSeconds,
                    playCount: h.playCount
                )
                return PlaybackPersistenceStore.RestoredHistoryItem(snapshot: snapshot, at: h.lastPlayedAt)
            }
            restoredHistoriesCount = await store.applyRestoredHistorySnapshots(historyItems)
            restoredSessionsCount = await store.applyRestoredSessions(payload.sessions)
            if let cps = payload.checkpoints {
                restoredCheckpointsCount = await store.applyRestoredCheckpoints(cps)
            }
        }

        NotificationCenter.default.post(name: .workTagsChanged, object: nil)

        return NeiroRestoreResult(
            restoredBookmarks: restoredBookmarksCount,
            restoredSessions: restoredSessionsCount,
            restoredHistories: restoredHistoriesCount,
            restoredCheckpoints: restoredCheckpointsCount,
            restoredPreferences: restoredPrefsCount,
            hasCustomCover: payload.customCoverJPEGData != nil
        )
    }
}
