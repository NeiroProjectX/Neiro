import Foundation
import Observation

// MARK: - 音频缓存设置

/// 持久化音频缓存容量与保留期，损坏或未知值恢复默认。
/// 容量以字节保存，保留期以天数保存，零表示无限期。
@MainActor
@Observable
final class AudioCacheSettings {
    static let capacityKey = "neiro.audioCache.capacityBytes"
    static let retentionKey = "neiro.audioCache.retention"

    private(set) var capacity: AudioCacheCapacity

    private(set) var retention: AudioCacheRetention

    private let defaults: UserDefaults

    /// 设置实际变更后通知维护协调器；仅支持一个订阅者。
    var onSettingsChanged: (() -> Void)?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.capacity = Self.loadCapacity(from: defaults)
        self.retention = Self.loadRetention(from: defaults)
    }

    /// 设置并持久化缓存容量；仅接受 `optionsBytes` 中的标准档位，相同值或遗留/非法值直接返回 false 且不写盘或触发回调。
    /// 运行时 `capacity.bytes` 恒为标准档位，遗留 256 MiB 步进值仅在启动加载时迁移。
    @discardableResult
    func setCapacity(_ value: AudioCacheCapacity) -> Bool {
        // 仅允许新档位；遗留 256MiB 值或其他值一律拒绝，避免大数字显示 268MB 但 Slider 回退。
        guard AudioCacheCapacity.isOptionBytes(value.bytes) else { return false }
        guard value != capacity else { return false }
        capacity = value
        defaults.set(value.bytes, forKey: Self.capacityKey)
        onSettingsChanged?()
        return true
    }

    /// 设置保留期并持久化；非法值（!isValid）不消费、不持久化、不触发回调；
    /// 相同值跳过。返回是否实际变更。
    @discardableResult
    func setRetention(_ value: AudioCacheRetention) -> Bool {
        guard value.isValid else { return false }
        guard value != retention else { return false }
        retention = value
        defaults.set(Self.encodeRetention(value), forKey: Self.retentionKey)
        onSettingsChanged?()
        return true
    }

    // MARK: - 持久化编解码

    /// 保留期编为 sentinel 整数：unlimited → 0；白名单 days(n) → n。
    /// 非法 case（不应到达，setRetention 已 guard isValid）返回 -1，loadRetention 会回退默认。
    private static func encodeRetention(_ r: AudioCacheRetention) -> Int {
        switch r {
        case .unlimited: return 0
        case .days(let d): return r.isValid ? d : -1
        }
    }

    /// 从 UserDefaults 读取缓存容量：新档位直接使用；旧 256 MiB 步进遗留值按最近档位（等距取低）迁移并回写；
    /// 缺失、类型不匹配或非法值清除脏键并回退默认 2000 MB。经 `NSNumber.int64Value` 读取以规避 `Int` 桥接截断。
    private static func loadCapacity(from defaults: UserDefaults) -> AudioCacheCapacity {
        guard let num = defaults.object(forKey: capacityKey) as? NSNumber else {
            return .defaultCapacity
        }
        let bytes = num.int64Value
        guard let cap = AudioCacheCapacity(bytes: bytes) else {
            defaults.removeObject(forKey: capacityKey)
            return .defaultCapacity
        }
        // 旧 256 MiB 步进遗留值迁移到最近新档位（平局取低）并回写；
        // 避免下次启动重复迁移，已有合法档位直接使用。
        if AudioCacheCapacity.isLegacyCapacityBytes(bytes) {
            let migrated = AudioCacheCapacity.nearestOption(to: bytes)
            defaults.set(migrated.bytes, forKey: capacityKey)
            return migrated
        }
        return cap
    }

    /// 从 UserDefaults 读取缓存保留期：`0` 映射为 `.unlimited`，正整数须在 `{1, 3, 7, 14, 30, 90}` 白名单内；
    /// 缺失、类型不匹配或越界时清除脏键并回退默认 3 天。经 `NSNumber.int64Value` 读取以兼容整数桥接。
    private static func loadRetention(from defaults: UserDefaults) -> AudioCacheRetention {
        guard let num = defaults.object(forKey: retentionKey) as? NSNumber else {
            return .defaultOption
        }
        let raw = num.int64Value
        if raw == 0 { return .unlimited }
        guard let ret = AudioCacheRetention(days: Int(raw)) else {
            defaults.removeObject(forKey: retentionKey)
            return .defaultOption
        }
        return ret
    }
}
