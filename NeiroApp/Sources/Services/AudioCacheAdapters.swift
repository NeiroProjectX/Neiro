import Foundation
import SwiftUI

// MARK: - 音频磁盘缓存适配器
// 清理与计量在后台执行，避免占用 MainActor；轻量读取由 loader 后台队列调用。

/// 将 AudioDiskCache 的同步存储操作适配为异步区间缓存接口。
/// 清单缺失或区间不可读时返回 nil；过期写入等预期软错误返回 false，未知 I/O 错误向上传播。
/// 仅成功写入后调用 `onCacheWrite`，由集成层切回 MainActor 调度维护。
final class AudioDiskCacheStoreAdapter: AudioRangeCacheStore {
    let cache: AudioDiskCache
    let onCacheWrite: (@Sendable (AudioCacheKey) -> Void)?

    init(cache: AudioDiskCache,
         onCacheWrite: (@Sendable (AudioCacheKey) -> Void)? = nil) {
        self.cache = cache
        self.onCacheWrite = onCacheWrite
    }

    func currentWriteEpoch() async -> UInt64 {
        cache.currentWriteEpoch()
    }

    func manifest(for key: AudioCacheKey) async throws -> AudioCacheManifest? {
        try cache.manifest(for: key)
    }

    func read(key: AudioCacheKey, range: ByteRange) async throws -> Data? {
        let data = try cache.cachedData(for: key, range: range)
        // 命中后更新 LRU 访问时间，使保留期/LRU 反映“最近实际播放”而非首次写入。
        // touchAccess 按访问间隔节流；访问时间更新失败不影响已读取的数据。
        if data != nil {
            try? cache.touchAccess(for: key)
        }
        return data
    }

    func write(key: AudioCacheKey,
               range: ByteRange,
               data: Data,
               contentLength: Int64,
               expectedEpoch: UInt64) async throws -> Bool {
        do {
            try cache.writeRange(key: key,
                                 contentLength: contentLength,
                                 range: range,
                                 data: data,
                                 expectedEpoch: expectedEpoch)
            onCacheWrite?(key)
            return true
        } catch let error as AudioDiskCacheError {
            // 缓存域错误只拒绝本次写入，避免中断网络播放。
            return false
        } catch {
            // 未知 I/O 错误保留给调用方诊断。
            throw error
        }
    }
}

// MARK: - Clearing 适配器

/// 提供音频缓存的异步清理与可靠容量计量。
/// 清理在后台执行，递增 epoch 拒绝迟到写入；删除、重建与扫描失败向上传播。
/// 容量按清单 cachedBytes 求和，不能使用稀疏文件的逻辑长度。
final class AudioDiskCacheClearingAdapter: AudioCacheClearing {
    let cache: AudioDiskCache

    init(cache: AudioDiskCache) {
        self.cache = cache
    }

    var rootURL: URL { cache.rootURL }

    func clearAllCoordinated() async throws -> Int64 {
        try await Task.detached(priority: .utility) { [cache] in
            try cache.clearAllCoordinated()
        }.value
    }

    func currentCachedBytes() async throws -> Int64 {
        try await Task.detached(priority: .utility) { [cache] in
            try cache.currentCachedBytes()
        }.value
    }
}

// MARK: - 生产缓存栈工厂

/// 构建共享同一 AudioDiskCache 的存储、清理与维护组件。
/// 端点候选由调用方注入；成功写入后切回 MainActor 触发缓存维护。
/// 可注入缓存与设置实例，隔离测试和生产存储。
@MainActor
struct AudioCacheStack {
    let settings: AudioCacheSettings
    let diskCache: AudioDiskCache
    let maintenance: AudioCacheMaintenance
    let storeAdapter: AudioDiskCacheStoreAdapter
    let resolver: AudioStreamEndpointResolver
    let clearingAdapter: AudioDiskCacheClearingAdapter

    /// 将注入的缓存与设置连接到同一维护协调器。
    @MainActor
    init(candidateProvider: @escaping AudioEndpointCandidateProvider,
         diskCache: AudioDiskCache,
         settings: AudioCacheSettings) {
        self.settings = settings
        self.diskCache = diskCache
        let maintenance = AudioCacheMaintenance(cache: diskCache, settings: settings)
        self.maintenance = maintenance
        self.storeAdapter = AudioDiskCacheStoreAdapter(
            cache: diskCache,
            onCacheWrite: { [weak maintenance] _ in
                Task { @MainActor in maintenance?.trigger(.cacheWrite) }
            })
        self.resolver = AudioStreamEndpointResolver(candidateProvider: candidateProvider)
        self.clearingAdapter = AudioDiskCacheClearingAdapter(cache: diskCache)
    }
}

// MARK: - SwiftUI 环境注入
// NeiroApp 注入共享清理适配器与维护协调器；缺失时按未配置缓存接口处理。

private struct AudioCacheClearingEnvironmentKey: EnvironmentKey {
    static let defaultValue: AudioCacheClearing? = nil
}

private struct AudioCacheMaintenanceEnvironmentKey: EnvironmentKey {
    static let defaultValue: AudioCacheMaintenance? = nil
}

extension EnvironmentValues {
    /// 音频缓存清理与计量 seam。nil 时 StorageView 回退无 seam 路径。
    var audioCacheClearing: AudioCacheClearing? {
        get { self[AudioCacheClearingEnvironmentKey.self] }
        set { self[AudioCacheClearingEnvironmentKey.self] = newValue }
    }
    /// 音频缓存维护协调器。StorageView 打开时触发 `.storageViewOpen` 维护。
    var audioCacheMaintenance: AudioCacheMaintenance? {
        get { self[AudioCacheMaintenanceEnvironmentKey.self] }
        set { self[AudioCacheMaintenanceEnvironmentKey.self] = newValue }
    }
}

private struct AudioPrefetchCoordinatorEnvironmentKey: EnvironmentKey {
    static let defaultValue: AudioPrefetchCoordinator? = nil
}

private struct AudioDiskCacheEnvironmentKey: EnvironmentKey {
    static let defaultValue: AudioDiskCache? = nil
}

private struct AudioCacheProgressStoreEnvironmentKey: EnvironmentKey {
    static let defaultValue: AudioCacheProgressStore? = nil
}

extension EnvironmentValues {
    /// 音频离线预取协调器；actor 无法经 `.environment(_:)` 直传，故走环境键。
    /// nil 时调用方按无预取能力处理。
    var audioPrefetchCoordinator: AudioPrefetchCoordinator? {
        get { self[AudioPrefetchCoordinatorEnvironmentKey.self] }
        set { self[AudioPrefetchCoordinatorEnvironmentKey.self] = newValue }
    }
    /// 共享音频磁盘缓存实例；离线展柜据此删除条目与切换用户保留标记。
    /// nil 时调用方按无缓存能力处理，禁止自行新建实例。
    var audioDiskCache: AudioDiskCache? {
        get { self[AudioDiskCacheEnvironmentKey.self] }
        set { self[AudioDiskCacheEnvironmentKey.self] = newValue }
    }
    /// 跨页面缓存进度发布源；文件行与展柜据此呈现行内三态进度。
    /// nil 时调用方按无进度可读处理，禁止自行新建实例。
    var audioCacheProgressStore: AudioCacheProgressStore? {
        get { self[AudioCacheProgressStoreEnvironmentKey.self] }
        set { self[AudioCacheProgressStoreEnvironmentKey.self] = newValue }
    }
}
