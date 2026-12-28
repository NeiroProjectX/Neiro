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

/// 单个隔离存储域（官方账号 / 访客 / 自建 Kikoeru 服务器）的迁移备份快照。
struct BackupScopedStorage: Codable, Sendable {
    let scopeKey: String
    let bookmarks: [SoundBookmark]
    let sessions: [BackupSessionRecord]
    let histories: [BackupHistoryRecord]
    var checkpoints: [BackupCheckpointRecord]? = nil
    var footprints: [Work]? = nil
    var searchHistory: [String]? = nil
    var workMetadata: [WorkTasteMetadata]? = nil
    var standbyQueue: StandbyQueueSnapshot? = nil
    var selfHostedFileTreeLibrary: SelfHostedFileTreeSnapshot? = nil

    var isEmpty: Bool {
        bookmarks.isEmpty &&
        sessions.isEmpty &&
        histories.isEmpty &&
        (checkpoints?.isEmpty ?? true) &&
        (footprints?.isEmpty ?? true) &&
        (searchHistory?.isEmpty ?? true) &&
        (workMetadata?.isEmpty ?? true) &&
        standbyQueue == nil &&
        (selfHostedFileTreeLibrary?.isEmpty ?? true)
    }
}

/// 备份有效负载 (V2/V3)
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
    var selfHostedServers: [SelfHostedServerProfile]? = nil
    var scopedStorages: [BackupScopedStorage]? = nil
    var activeScopeKey: String? = nil
    var workMetadata: [WorkTasteMetadata]? = nil
    var standbyQueue: StandbyQueueSnapshot? = nil
    var externalPersonalLibrary: ExternalPersonalLibrarySnapshot? = nil

    init(
        bookmarks: [SoundBookmark],
        sessions: [BackupSessionRecord],
        histories: [BackupHistoryRecord],
        checkpoints: [BackupCheckpointRecord]? = nil,
        audioEffectsData: Data? = nil,
        blocklistData: Data? = nil,
        footprints: [Work]? = nil,
        customCoverJPEGData: Data?,
        preferences: [String: String],
        typedPreferences: [String: BackupPreferenceValue]? = nil,
        selfHostedServers: [SelfHostedServerProfile]? = nil,
        scopedStorages: [BackupScopedStorage]? = nil,
        activeScopeKey: String? = nil,
        workMetadata: [WorkTasteMetadata]? = nil,
        standbyQueue: StandbyQueueSnapshot? = nil,
        externalPersonalLibrary: ExternalPersonalLibrarySnapshot? = nil
    ) {
        self.bookmarks = bookmarks
        self.sessions = sessions
        self.histories = histories
        self.checkpoints = checkpoints
        self.audioEffectsData = audioEffectsData
        self.blocklistData = blocklistData
        self.footprints = footprints
        self.customCoverJPEGData = customCoverJPEGData
        self.preferences = preferences
        self.typedPreferences = typedPreferences
        self.selfHostedServers = selfHostedServers
        self.scopedStorages = scopedStorages
        self.activeScopeKey = activeScopeKey
        self.workMetadata = workMetadata
        self.standbyQueue = standbyQueue
        self.externalPersonalLibrary = externalPersonalLibrary
    }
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
        AppearanceSettings.pipFollowsAppearanceKey,
        AppearanceSettings.pipBackgroundRGBKey,
        AppearanceSettings.pipTextRGBKey,
        AppearanceSettings.savedColorSwatchesKey,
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
        TrackSelectionPolicy.preferSleepVersionStorageKey,
        PlayerPreferencesKeys.seekStepSeconds,
        PlayerPreferencesKeys.sleepFadeOutEnabled,
        PlayerPreferencesKeys.rewindOnInterruption,
        PlayerPreferencesKeys.systemVolumeEnabled,
        PlayerPreferencesKeys.blockSpeakerPlayback,
        InteractionPreferencesKeys.defaultHomeFeed,
        InteractionPreferencesKeys.defaultHomeOrder,
        InteractionPreferencesKeys.defaultHomeSort,
        InteractionPreferencesKeys.defaultHomePageSize,
        InteractionPreferencesKeys.cardTagDensity,
        InteractionPreferencesKeys.listCoverEffect,
        InteractionPreferencesKeys.workCardLayoutMode,
        InteractionPreferencesKeys.defaultSubtitleOnly,
        InteractionPreferencesKeys.hapticFeedbackEnabled,
        InteractionPreferencesKeys.keepScreenAwakeDuringPlayback,
        InteractionPreferencesKeys.recordSearchHistory,
        InteractionPreferencesKeys.launchSplashEnabled,
        InteractionPreferencesKeys.playerArtworkZoomEnabled,
        APIClient.pureOfflineModeKey,
        SelfHostedServerStore.enabledStorageKey,
        ExternalSourcesSettings.enabledStorageKey,
        ExternalSourcesSettings.entryPlacementStorageKey,
        ExternalSourcesSettings.providerOrderStorageKey,
        ExternalSourcesSettings.selectedProviderStorageKey,
        ExternalSourcesSettings.activeHomeProviderStorageKey,
        LocalAudioSource.homeVisibilityStorageKey,
        ClipboardWorkCoordinator.settingsKey,
        FileBrowserPreferencesKeys.hideSubtitles,
        EndpointSettingsStore.persistentModeKey,
        NetworkRouteManager.proxyModeKey,
        NetworkRouteManager.proxyHostKey,
        NetworkRouteManager.proxyPortKey,
        NetworkRouteManager.proxyAuthKey,
        NetworkRouteManager.proxyUserKey
    ]

    /// 旧版字符串偏好回退解码时必须保持为 String 的键，避免纯数字标题被误转为整数。
    private static let stringOnlyPreferenceKeys: Set<String> = [
        LanguagePreference.storageKey,
        AppearanceSettings.modeKey,
        AppearanceSettings.accentKey,
        AppearanceSettings.savedColorSwatchesKey,
        PlayerPreferencesKeys.pageOrder,
        PlayerPreferencesKeys.disabledPages,
        "neiro.privacy.disguiseTitle",
        "neiro.privacy.disguiseArtist",
        "neiro.privacy.disguiseAlbum",
        TrackSelectionPolicy.audioFormatOrderStorageKey,
        InteractionPreferencesKeys.defaultHomeFeed,
        InteractionPreferencesKeys.defaultHomeOrder,
        InteractionPreferencesKeys.defaultHomeSort,
        InteractionPreferencesKeys.cardTagDensity,
        InteractionPreferencesKeys.listCoverEffect,
        InteractionPreferencesKeys.workCardLayoutMode,
        ExternalSourcesSettings.entryPlacementStorageKey,
        ExternalSourcesSettings.selectedProviderStorageKey,
        ExternalSourcesSettings.activeHomeProviderStorageKey,
        NetworkRouteManager.proxyModeKey,
        NetworkRouteManager.proxyHostKey,
        NetworkRouteManager.proxyUserKey
    ]

    /// 旧版字符串偏好回退解码时的布尔开关键（旧版 `"1"`/`"0"` 需还原为真实 Bool）。
    private static let boolPreferenceKeys: Set<String> = [
        "showRankingEntryOnHome",
        "showBlindBoxEntryOnHome",
        "blurContentInAppSwitcher",
        "neiro.player.showInlineSubtitle",
        "mergeWorkMultiEditions",
        AppearanceSettings.pipFollowsAppearanceKey,
        "neiro.relatedWorks.showSimilar",
        "neiro.relatedWorks.showCircle",
        "neiro.relatedWorks.showVoiceActor",
        RelatedWorksDisplaySettings.showSeriesTimelineKey,
        "neiro.resumePrompt.askOnEnterWork",
        PlayerPreferencesKeys.pagingEnabled,
        AudioPlayerService.lockScreenDisguiseStorageKey,
        TrackSelectionPolicy.preferNoSoundEffectsStorageKey,
        TrackSelectionPolicy.preferLossyFormatsStorageKey,
        TrackSelectionPolicy.preferSleepVersionStorageKey,
        PlayerPreferencesKeys.sleepFadeOutEnabled,
        PlayerPreferencesKeys.rewindOnInterruption,
        PlayerPreferencesKeys.systemVolumeEnabled,
        PlayerPreferencesKeys.blockSpeakerPlayback,
        InteractionPreferencesKeys.defaultSubtitleOnly,
        InteractionPreferencesKeys.hapticFeedbackEnabled,
        InteractionPreferencesKeys.keepScreenAwakeDuringPlayback,
        InteractionPreferencesKeys.recordSearchHistory,
        InteractionPreferencesKeys.launchSplashEnabled,
        InteractionPreferencesKeys.playerArtworkZoomEnabled,
        APIClient.pureOfflineModeKey,
        SelfHostedServerStore.enabledStorageKey,
        ExternalSourcesSettings.enabledStorageKey,
        LocalAudioSource.homeVisibilityStorageKey,
        ClipboardWorkCoordinator.settingsKey,
        FileBrowserPreferencesKeys.hideSubtitles,
        NetworkRouteManager.proxyAuthKey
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
        AppearanceSettings.shared.reloadFromDefaults(defaults)
        if let langRaw = defaults.string(forKey: LanguagePreference.storageKey),
           let choice = LanguagePreference.Choice(rawValue: langRaw) {
            LanguagePreference.shared.choice = choice
        }
        AudioPlayerService.shared.triggerDisguiseRefresh()
        ScreenIdleTimerController.shared.refreshPreference()
        SelfHostedServerStore.shared.reloadFromDefaults(defaults)
        ExternalSourcesSettings.shared.reloadFromDefaults(defaults)
        NetworkRouteManager.shared.reloadFromDefaults(defaults)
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

    /// 收集书签胶囊、收听历史/会话/断点、自定义封面、音效预设、屏蔽名单、试听足迹与强类型偏好设置，
    private func currentActiveScopeKey() -> String {
        SelfHostedServerStore.shared.activeServer?.storageAccountKey
            ?? AccountRegistryStore().activeAccountKey
            ?? AccountStorageScope.guestFolderName
    }

    /// 迷你播放器待命队列始终按当前官方账号或访客隔离保存，切自建服务器期间不切库。
    private func currentStandbyScopeKey() -> String {
        AccountRegistryStore().activeAccountKey ?? AccountStorageScope.guestFolderName
    }

    /// 过滤允许写入备份的记录：剔除本地导入音频 (`local/`) 与 `0` 主键；保留主站/自建编目作品，
    /// 以及自建目录/无番号音轨以负数虚拟作品 ID 记录的收听会话。
    nonisolated static func isBackupEligiblePersistenceRecord(
        workID: Int,
        trackHash: String?,
        scopeKey: String?
    ) -> Bool {
        let hash = trackHash ?? ""
        if hash.hasPrefix("local/") { return false }
        if workID > 0 { return true }
        guard workID != 0 else { return false }
        if let scopeKey, !scopeKey.isEmpty {
            return scopeKey.hasPrefix("selfhosted_")
        }
        return !hash.isEmpty
    }

    private func exportPersistenceRecords(
        from store: PlaybackPersistenceStore,
        scopeKey: String?
    ) async -> (
        sessions: [BackupSessionRecord],
        histories: [BackupHistoryRecord],
        checkpoints: [BackupCheckpointRecord]
    ) {
        let rawSessions = await store.fetchAllSessionsForBackup()
        let sessions = rawSessions
            .filter { Self.isBackupEligiblePersistenceRecord(workID: $0.workID, trackHash: $0.trackHash, scopeKey: scopeKey) }
            .map { BackupSessionRecord(from: $0) }

        let rawHistories = await store.fetchAllHistoriesForBackup()
        let histories = rawHistories
            .filter { Self.isBackupEligiblePersistenceRecord(workID: $0.workID, trackHash: $0.lastTrackHash, scopeKey: scopeKey) }
            .map { BackupHistoryRecord(from: $0) }

        let rawCheckpoints = await store.fetchAllCheckpointsForBackup()
        let checkpoints = rawCheckpoints
            .filter { Self.isBackupEligiblePersistenceRecord(workID: $0.workID, trackHash: $0.trackHash, scopeKey: scopeKey) }
            .map { BackupCheckpointRecord(from: $0) }

        return (sessions, histories, checkpoints)
    }

    private func applyPersistencePayload(
        sessions: [BackupSessionRecord],
        histories: [BackupHistoryRecord],
        checkpoints: [BackupCheckpointRecord]?,
        scopeKey: String?,
        to store: PlaybackPersistenceStore
    ) async -> (sessions: Int, histories: Int, checkpoints: Int) {
        let historyItems: [PlaybackPersistenceStore.RestoredHistoryItem] = histories
            .filter { Self.isBackupEligiblePersistenceRecord(workID: $0.workID, trackHash: $0.lastTrackHash, scopeKey: scopeKey) }
            .map { h in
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
        let restoredHistoriesCount = await store.applyRestoredHistorySnapshots(historyItems)
        let filteredSessions = sessions.filter {
            Self.isBackupEligiblePersistenceRecord(workID: $0.workID, trackHash: $0.trackHash, scopeKey: scopeKey)
        }
        let restoredSessionsCount = await store.applyRestoredSessions(filteredSessions)
        var restoredCheckpointsCount = 0
        if let checkpoints {
            let filteredCheckpoints = checkpoints.filter {
                Self.isBackupEligiblePersistenceRecord(workID: $0.workID, trackHash: $0.trackHash, scopeKey: scopeKey)
            }
            restoredCheckpointsCount = await store.applyRestoredCheckpoints(filteredCheckpoints)
        }
        return (restoredSessionsCount, restoredHistoriesCount, restoredCheckpointsCount)
    }

    /// 编码为带 SHA-256 校验的 JSON 信封后经 `.zlib` 压缩写入临时 `.neiro` 文件。
    func createBackup(persistenceStore: PlaybackPersistenceStore?) async throws -> NeiroBackupResult {
        let bookmarks = SoundBookmarkStore.shared.bookmarks
        let activeScopeKey = currentActiveScopeKey()
        let standbyScopeKey = currentStandbyScopeKey()

        let sessions: [BackupSessionRecord]
        let histories: [BackupHistoryRecord]
        let checkpoints: [BackupCheckpointRecord]
        if let store = persistenceStore {
            let exported = await exportPersistenceRecords(from: store, scopeKey: activeScopeKey)
            sessions = exported.sessions
            histories = exported.histories
            checkpoints = exported.checkpoints
        } else {
            sessions = []
            histories = []
            checkpoints = []
        }

        let customCoverData = DisguiseCoverStore.loadCustomCover()?.jpegData(compressionQuality: 0.9)

        let audioEffectsData = UserDefaults.standard.data(forKey: AudioEffectsSettingsStore.defaultKey)

        let blocklistData = UserDefaults.standard.data(forKey: BlocklistStore.defaultKey)

        let footprints = FootprintsStore.shared.footprints
        let activeWorkMetadata = WorkMetadataSnapshotStore.shared.allRecords
        let activeStandbyDir = AccountStorageScope.standbyDirectory(forAccountKey: standbyScopeKey)
        let activeStandbyQueue = activeStandbyDir.flatMap { StandbyQueueStore.readSnapshot(inDirectory: $0) }

        let collectedPrefs = Self.collectPreferences(from: .standard)

        let selfHostedServers = SelfHostedServerStore.shared.servers
        var orderedScopeKeys: [String] = []
        var seenScopeKeys = Set<String>()
        for key in [activeScopeKey] + AccountStorageScope.allExistingScopeKeys() + selfHostedServers.map(\.storageAccountKey) {
            let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seenScopeKeys.insert(trimmed).inserted else { continue }
            orderedScopeKeys.append(trimmed)
        }

        var scopedStorages: [BackupScopedStorage] = []
        for scopeKey in orderedScopeKeys {
            let scopeSearchHistory = SearchHistoryStore.shared.entries(forScope: scopeKey)
            let scopeDir = AccountStorageScope.scopeDirectory(forAccountKey: scopeKey)
            let scopeFileTree = scopeKey.hasPrefix("selfhosted_")
                ? scopeDir.map { ExternalPersonalLibraryStore.readSelfHostedSnapshot(inDirectory: $0) }
                : nil
            if scopeKey == activeScopeKey {
                let entry = BackupScopedStorage(
                    scopeKey: scopeKey,
                    bookmarks: bookmarks,
                    sessions: sessions,
                    histories: histories,
                    checkpoints: checkpoints.isEmpty ? nil : checkpoints,
                    footprints: footprints.isEmpty ? nil : footprints,
                    searchHistory: scopeSearchHistory.isEmpty ? nil : scopeSearchHistory,
                    workMetadata: activeWorkMetadata.isEmpty ? nil : activeWorkMetadata,
                    standbyQueue: activeStandbyQueue,
                    selfHostedFileTreeLibrary: (scopeFileTree?.isEmpty ?? true) ? nil : scopeFileTree
                )
                if !entry.isEmpty {
                    scopedStorages.append(entry)
                }
                continue
            }

            let scopeBookmarks = scopeDir.map { SoundBookmarkStore.readBookmarks(inDirectory: $0) } ?? []
            let scopeFootprints = scopeDir.map { FootprintsStore.readFootprints(inDirectory: $0) } ?? []
            let scopeMetadata = scopeDir.map { WorkMetadataSnapshotStore.readMetadataRecords(inDirectory: $0) } ?? []
            let scopeStandby = scopeDir.flatMap { StandbyQueueStore.readSnapshot(inDirectory: $0) }

            var scopeSessions: [BackupSessionRecord] = []
            var scopeHistories: [BackupHistoryRecord] = []
            var scopeCheckpoints: [BackupCheckpointRecord] = []
            if let dbURL = AccountStorageScope.playbackStoreURL(forAccountKey: scopeKey),
               FileManager.default.fileExists(atPath: dbURL.path),
               AccountStorageScope.sqliteStoreHasAnyRecords(at: dbURL),
               let container = PlaybackContainerBootstrap.make(url: dbURL).container {
                let tempStore = PlaybackPersistenceStore(container: container)
                let exported = await exportPersistenceRecords(from: tempStore, scopeKey: scopeKey)
                scopeSessions = exported.sessions
                scopeHistories = exported.histories
                scopeCheckpoints = exported.checkpoints
            }

            let entry = BackupScopedStorage(
                scopeKey: scopeKey,
                bookmarks: scopeBookmarks,
                sessions: scopeSessions,
                histories: scopeHistories,
                checkpoints: scopeCheckpoints.isEmpty ? nil : scopeCheckpoints,
                footprints: scopeFootprints.isEmpty ? nil : scopeFootprints,
                searchHistory: scopeSearchHistory.isEmpty ? nil : scopeSearchHistory,
                workMetadata: scopeMetadata.isEmpty ? nil : scopeMetadata,
                standbyQueue: scopeStandby,
                selfHostedFileTreeLibrary: (scopeFileTree?.isEmpty ?? true) ? nil : scopeFileTree
            )
            if !entry.isEmpty {
                scopedStorages.append(entry)
            }
        }

        let exportedExternal = ExternalPersonalLibraryStore.shared.exportExternalSnapshot()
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
            typedPreferences: collectedPrefs.typed,
            selfHostedServers: selfHostedServers,
            scopedStorages: scopedStorages.isEmpty ? nil : scopedStorages,
            activeScopeKey: activeScopeKey,
            workMetadata: activeWorkMetadata.isEmpty ? nil : activeWorkMetadata,
            standbyQueue: activeStandbyQueue,
            externalPersonalLibrary: exportedExternal.isEmpty ? nil : exportedExternal
        )

        let payloadData = try jsonEncoder.encode(payload)
        let checksumSHA256 = Self.sha256Hex(of: payloadData)

        let manifest = NeiroBackupManifest(
            version: 3,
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

        guard let compressed = try? (envelopeData as NSData).compressed(using: .zlib) as Data else {
            throw NeiroBackupError.exportFailed("数据压缩失败")
        }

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

    /// 校验并还原本地 `.neiro` 备份文件（含体积上限、版本及 payload SHA-256 校验），同时热更新各内存单实例状态。
    func restore(
        from fileURL: URL,
        persistenceStore: PlaybackPersistenceStore?,
        overwriteExisting: Bool = true
    ) async throws -> NeiroRestoreResult {
        if let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
           let size = attrs[.size] as? NSNumber,
           size.intValue > Self.maxCompressedBytes {
            throw NeiroBackupError.dataCorrupted("备份文件体积超过安全上限")
        }
        let rawData = try Data(contentsOf: fileURL)
        guard rawData.count <= Self.maxCompressedBytes else {
            throw NeiroBackupError.dataCorrupted("备份文件体积超过安全上限")
        }

        let decompressedData = try Self.decompressZlib(rawData, maxBytes: Self.maxDecompressedBytes)

        let envelope = try jsonDecoder.decode(NeiroBackupEnvelope.self, from: decompressedData)
        guard envelope.manifest.version <= 3 else {
            throw NeiroBackupError.unsupportedVersion(envelope.manifest.version)
        }

        // 优先校验原始 payload 字节切片，再回落重编码校验以兼容 JSON 格式化差异。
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
                NeiroLogger(category: "Backup").error("备份恢复校验失败：SHA-256 不匹配")
                throw NeiroBackupError.checksumMismatch
            }
        }

        let payload = envelope.payload
        let activeScopeKey = currentActiveScopeKey()
        let standbyScopeKey = currentStandbyScopeKey()
        let scopedList = payload.scopedStorages ?? []
        // 若备份携带源作用域标记且与当前设备不一致，或含其他已隔离账号而当前处于访客态，避免把源账号顶层记录错灌入 guest。
        let shouldRouteByExplicitScopes: Bool = {
            guard !scopedList.isEmpty else { return false }
            if let sourceActive = payload.activeScopeKey {
                return sourceActive != activeScopeKey
            }
            return activeScopeKey == AccountStorageScope.guestFolderName
                && scopedList.contains(where: { $0.scopeKey != AccountStorageScope.guestFolderName })
        }()

        // 校验与解压全部通过后再清理现有账号数据，避免损坏备份误删本机记录；先停播暂停态旧曲目并释放所有后台数据库句柄，防孤儿容器竞态或旧断点写入新库。
        if overwriteExisting {
            if !AudioPlayerService.shared.isPlaying,
               !AudioPlayerService.shared.wantsToPlay,
               !AudioPlayerService.shared.hasActiveDirectVideoSession,
               AudioPlayerService.shared.currentTrack != nil {
                AudioPlayerService.shared.stopPlayback(sentTerminalPersistenceEvent: false)
                await AudioPlayerService.shared.waitForPendingPersistence()
            }
            await AudioPlayerService.shared.releaseAllAuxiliaryPersistenceScopes(refreshTotals: false)
            SoundBookmarkStore.shared.clearAll()
            WorkMetadataSnapshotStore.shared.clearAll()
            FootprintsStore.shared.clear()
            if let dir = AccountStorageScope.standbyDirectory(forAccountKey: standbyScopeKey) {
                StandbyQueueStore.writeSnapshot(nil, toDirectory: dir, overwriteExisting: true)
            }
            if activeStandbyScopeDiffers(activeScopeKey: activeScopeKey, standbyScopeKey: standbyScopeKey),
               let dir = AccountStorageScope.standbyDirectory(forAccountKey: activeScopeKey) {
                StandbyQueueStore.writeSnapshot(nil, toDirectory: dir, overwriteExisting: true)
            }
            if let store = persistenceStore {
                await store.wipeAllDataForBackupRestore()
            }
        }

        var restoredBookmarksCount = 0
        if !shouldRouteByExplicitScopes {
            restoredBookmarksCount = SoundBookmarkStore.shared.mergeRestored(payload.bookmarks)
            if let metadata = payload.workMetadata, !metadata.isEmpty {
                _ = WorkMetadataSnapshotStore.shared.mergeRestored(metadata, overwriteExisting: overwriteExisting)
            }
            if let dir = AccountStorageScope.standbyDirectory(forAccountKey: standbyScopeKey),
               payload.standbyQueue != nil || overwriteExisting {
                StandbyQueueStore.writeSnapshot(payload.standbyQueue, toDirectory: dir, overwriteExisting: overwriteExisting)
            }
        } else if let activeEntry = scopedList.first(where: { $0.scopeKey == activeScopeKey }) {
            restoredBookmarksCount = SoundBookmarkStore.shared.mergeRestored(activeEntry.bookmarks)
            if let metadata = activeEntry.workMetadata, !metadata.isEmpty {
                _ = WorkMetadataSnapshotStore.shared.mergeRestored(metadata, overwriteExisting: overwriteExisting)
            }
            if let dir = AccountStorageScope.standbyDirectory(forAccountKey: standbyScopeKey) {
                let standbyEntry = scopedList.first(where: { $0.scopeKey == standbyScopeKey })
                let standby = standbyEntry?.standbyQueue
                    ?? (standbyScopeKey == payload.activeScopeKey ? payload.standbyQueue : nil)
                if standby != nil || overwriteExisting {
                    StandbyQueueStore.writeSnapshot(standby, toDirectory: dir, overwriteExisting: overwriteExisting)
                }
            }
        }
        if activeScopeKey.hasPrefix("selfhosted_"),
           let activeEntry = scopedList.first(where: { $0.scopeKey == activeScopeKey }),
           let dir = AccountStorageScope.scopeDirectory(forAccountKey: activeScopeKey),
           activeEntry.selfHostedFileTreeLibrary != nil || overwriteExisting {
            ExternalPersonalLibraryStore.writeSelfHostedSnapshot(
                activeEntry.selfHostedFileTreeLibrary,
                toDirectory: dir,
                overwriteExisting: overwriteExisting
            )
            if let uuidStr = activeScopeKey.split(separator: "_", maxSplits: 1).last.map(String.init),
               let sid = UUID(uuidString: uuidStr) {
                ExternalPersonalLibraryStore.shared.reloadSelfHostedScope(.selfHosted(sid))
            }
        }

        if let fxData = payload.audioEffectsData {
            UserDefaults.standard.set(fxData, forKey: AudioEffectsSettingsStore.defaultKey)
            AudioPlayerService.shared.audioEffects.reloadFromStore()
        }

        if let blData = payload.blocklistData {
            UserDefaults.standard.set(blData, forKey: BlocklistStore.defaultKey)
            BlocklistStore.shared.reloadFromDefaults()
        }

        if !shouldRouteByExplicitScopes, let fp = payload.footprints, !fp.isEmpty {
            FootprintsStore.shared.restoreFootprints(fp)
        } else if shouldRouteByExplicitScopes,
                  let fp = scopedList.first(where: { $0.scopeKey == activeScopeKey })?.footprints,
                  !fp.isEmpty {
            FootprintsStore.shared.restoreFootprints(fp)
        }

        if payload.externalPersonalLibrary != nil || overwriteExisting {
            ExternalPersonalLibraryStore.shared.restoreExternalSnapshot(
                payload.externalPersonalLibrary,
                overwriteExisting: overwriteExisting
            )
        }

        if let coverData = payload.customCoverJPEGData, let img = UIImage(data: coverData) {
            DisguiseCoverStore.saveCustomCover(img)
        }

        let restoredPrefsCount = Self.applyRestoredPreferences(
            typed: payload.typedPreferences,
            legacy: payload.preferences,
            to: .standard
        )
        Self.reloadInMemorySettings(from: .standard)

        // 绕过旧墓碑批量还原持久化数据，按实际写入条数计数。
        var restoredSessionsCount = 0
        var restoredHistoriesCount = 0
        var restoredCheckpointsCount = 0
        if let store = persistenceStore {
            if !shouldRouteByExplicitScopes {
                let counts = await applyPersistencePayload(
                    sessions: payload.sessions,
                    histories: payload.histories,
                    checkpoints: payload.checkpoints,
                    scopeKey: activeScopeKey,
                    to: store
                )
                restoredSessionsCount = counts.sessions
                restoredHistoriesCount = counts.histories
                restoredCheckpointsCount = counts.checkpoints
            } else if let activeEntry = scopedList.first(where: { $0.scopeKey == activeScopeKey }) {
                let counts = await applyPersistencePayload(
                    sessions: activeEntry.sessions,
                    histories: activeEntry.histories,
                    checkpoints: activeEntry.checkpoints,
                    scopeKey: activeScopeKey,
                    to: store
                )
                restoredSessionsCount = counts.sessions
                restoredHistoriesCount = counts.histories
                restoredCheckpointsCount = counts.checkpoints
            }
        }

        // 还原全部隔离作用域（含其他官方账号、访客及自建 Kikoeru 服务器的数据与搜索历史）。
        if !scopedList.isEmpty {
            let preferredOfficialScope = payload.activeScopeKey
                .flatMap { $0.hasPrefix("selfhosted_") ? nil : $0 }
            var restoredSharedOfficialSearch = false
            for scoped in scopedList {
                if let sh = scoped.searchHistory {
                    if scoped.scopeKey.hasPrefix("selfhosted_") {
                        SearchHistoryStore.shared.replaceEntries(sh, forScope: scoped.scopeKey)
                    } else if let preferredOfficialScope {
                        if scoped.scopeKey == preferredOfficialScope {
                            SearchHistoryStore.shared.replaceEntries(sh, forScope: scoped.scopeKey)
                        }
                    } else if !restoredSharedOfficialSearch {
                        SearchHistoryStore.shared.replaceEntries(sh, forScope: scoped.scopeKey)
                        restoredSharedOfficialSearch = true
                    }
                }
                guard scoped.scopeKey != activeScopeKey else { continue }
                if let dir = AccountStorageScope.scopeDirectory(forAccountKey: scoped.scopeKey) {
                    if !scoped.bookmarks.isEmpty || overwriteExisting {
                        let written = scoped.bookmarks.count
                        SoundBookmarkStore.writeBookmarks(
                            scoped.bookmarks,
                            toDirectory: dir,
                            overwriteExisting: overwriteExisting
                        )
                        if shouldRouteByExplicitScopes {
                            restoredBookmarksCount += written
                        }
                    }
                    if let fp = scoped.footprints, (!fp.isEmpty || overwriteExisting) {
                        FootprintsStore.writeFootprints(fp, toDirectory: dir)
                    } else if overwriteExisting {
                        FootprintsStore.writeFootprints([], toDirectory: dir)
                    }
                    if let metadata = scoped.workMetadata, (!metadata.isEmpty || overwriteExisting) {
                        WorkMetadataSnapshotStore.writeMetadataRecords(
                            metadata,
                            toDirectory: dir,
                            overwriteExisting: overwriteExisting
                        )
                    } else if overwriteExisting {
                        WorkMetadataSnapshotStore.writeMetadataRecords(
                            [],
                            toDirectory: dir,
                            overwriteExisting: true
                        )
                    }
                    if scoped.standbyQueue != nil || overwriteExisting {
                        StandbyQueueStore.writeSnapshot(
                            scoped.standbyQueue,
                            toDirectory: dir,
                            overwriteExisting: overwriteExisting
                        )
                    }
                    if scoped.scopeKey.hasPrefix("selfhosted_"),
                       scoped.selfHostedFileTreeLibrary != nil || overwriteExisting {
                        ExternalPersonalLibraryStore.writeSelfHostedSnapshot(
                            scoped.selfHostedFileTreeLibrary,
                            toDirectory: dir,
                            overwriteExisting: overwriteExisting
                        )
                        if let uuidStr = scoped.scopeKey.split(separator: "_", maxSplits: 1).last.map(String.init),
                           let sid = UUID(uuidString: uuidStr) {
                            ExternalPersonalLibraryStore.shared.reloadSelfHostedScope(.selfHosted(sid))
                        }
                    }
                }
                let hasPlaybackRecords = !scoped.histories.isEmpty ||
                    !scoped.sessions.isEmpty ||
                    !(scoped.checkpoints?.isEmpty ?? true)
                if let dbURL = AccountStorageScope.playbackStoreURL(forAccountKey: scoped.scopeKey) {
                    let dbExists = FileManager.default.fileExists(atPath: dbURL.path)
                    if hasPlaybackRecords || (overwriteExisting && dbExists) {
                        if let container = PlaybackContainerBootstrap.make(url: dbURL).container {
                            let scopedStore = PlaybackPersistenceStore(container: container)
                            if overwriteExisting {
                                await scopedStore.wipeAllDataForBackupRestore()
                            }
                            if hasPlaybackRecords {
                                let counts = await applyPersistencePayload(
                                    sessions: scoped.sessions,
                                    histories: scoped.histories,
                                    checkpoints: scoped.checkpoints,
                                    scopeKey: scoped.scopeKey,
                                    to: scopedStore
                                )
                                if shouldRouteByExplicitScopes {
                                    restoredSessionsCount += counts.sessions
                                    restoredHistoriesCount += counts.histories
                                    restoredCheckpointsCount += counts.checkpoints
                                }
                            }
                        }
                    }
                }
            }
        }

        if overwriteExisting && (!scopedList.isEmpty || payload.selfHostedServers != nil) {
            let restoredScopeKeys = Set(scopedList.map(\.scopeKey))
            for existingScope in AccountStorageScope.allExistingScopeKeys() where existingScope.hasPrefix("selfhosted_") {
                if !restoredScopeKeys.contains(existingScope),
                   let uuidStr = existingScope.split(separator: "_", maxSplits: 1).last.map(String.init),
                   let sid = UUID(uuidString: uuidStr) {
                    ExternalPersonalLibraryStore.shared.clearSelfHostedScopeCompletely(.selfHosted(sid))
                    if existingScope != activeScopeKey,
                       let dir = AccountStorageScope.scopeDirectory(forAccountKey: existingScope) {
                        try? FileManager.default.removeItem(at: dir)
                    }
                }
            }
        }

        if let restoredServers = payload.selfHostedServers {
            SelfHostedServerStore.shared.restoreFromBackup(
                restoredServers,
                isEnabled: nil,
                overwriteExisting: overwriteExisting
            )
        }

        let shouldReloadStandby: Bool = {
            if overwriteExisting {
                return !AudioPlayerService.shared.isPlaying
                    && !AudioPlayerService.shared.wantsToPlay
                    && !AudioPlayerService.shared.hasActiveDirectVideoSession
            }
            return AudioPlayerService.shared.currentTrack == nil && !AudioPlayerService.shared.hasActiveDirectVideoSession
        }()
        if shouldReloadStandby {
            AudioPlayerService.shared.finishStorageScopeSwitch(
                toDirectory: AccountStorageScope.standbyDirectory(forAccountKey: standbyScopeKey),
                preservingActivePlayback: false
            )
        }
        let restoredMaxRev = (await persistenceStore?.maxKnownSessionRevision()) ?? 0
        await AudioPlayerService.shared.resyncPersistenceAfterBackupRestore(
            maxSessionRevision: restoredMaxRev,
            didOverwrite: overwriteExisting
        )

        NotificationCenter.default.post(name: .workTagsChanged, object: nil)
        NotificationCenter.default.post(name: AccountStorageScope.didSwitchNotification, object: nil)
        NeiroLogger(category: "Backup").info("备份恢复完成 (打点 \(restoredBookmarksCount), 历史 \(restoredHistoriesCount))")

        return NeiroRestoreResult(
            restoredBookmarks: restoredBookmarksCount,
            restoredSessions: restoredSessionsCount,
            restoredHistories: restoredHistoriesCount,
            restoredCheckpoints: restoredCheckpointsCount,
            restoredPreferences: restoredPrefsCount,
            hasCustomCover: payload.customCoverJPEGData != nil
        )
    }

    private func activeStandbyScopeDiffers(activeScopeKey: String, standbyScopeKey: String) -> Bool {
        activeScopeKey != standbyScopeKey
    }
}
