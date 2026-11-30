import Foundation

enum AudioEffectsSettingsError: Error, LocalizedError, Equatable {
    case unsupportedVersion(Int)
    case invalidValue(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedVersion(let version): return "无法读取版本 \(version) 的音效设置，已使用默认设置。"
        case .invalidValue(let reason): return "音效设置无效：\(reason)。"
        }
    }
}

/// Storage only: no observation or second mutable copy of the user's settings.
@MainActor
final class AudioEffectsSettingsStore {
    static let defaultKey = "audioEffects.settings.v1"

    private struct Envelope: Codable {
        let version: Int
        let settings: AudioEffectSettings
    }
    private let userDefaults: UserDefaults?
    private let key: String
    private var memoryData: Data?

    /// Nil uses isolated memory storage for previews and tests.
    init(userDefaults: UserDefaults? = nil, key: String = "audioEffects.settings.v1") {
        self.userDefaults = userDefaults
        self.key = key
    }

    func load() throws -> AudioEffectSettings? {
        let data: Data?
        if let userDefaults {
            guard let raw = userDefaults.object(forKey: key) else { return nil }
            guard let stored = raw as? Data else {
                throw AudioEffectsSettingsError.invalidValue("存储内容不是设置数据")
            }
            data = stored
        } else {
            data = memoryData
        }
        guard let data else { return nil }
        let envelope = try JSONDecoder().decode(Envelope.self, from: data)
        guard envelope.version == 1 else {
            throw AudioEffectsSettingsError.unsupportedVersion(envelope.version)
        }
        // 六段→十段迁移：解码时已把曲线搬到新频点，这里顺手写回规范化形式，
        // 迁移就只发生一次。写回失败不改变本次结果（内存里的设置已经是新格式），
        // 但下次启动会再迁一次——所以只在确实迁移过时尝试。
        if envelope.settings.migratedLegacyEQGains {
            try? save(envelope.settings)
        }
        return envelope.settings
    }

    func save(_ settings: AudioEffectSettings) throws {
        try settings.validate()
        let data = try JSONEncoder().encode(Envelope(version: 1, settings: settings))
        if let userDefaults {
            userDefaults.set(data, forKey: key)
        } else {
            memoryData = data
        }
    }
}
