import Foundation
import Observation

/// 外部音源注册表：按设置决定启用的 provider，并统一分配会话内本地 ID。
/// provider 只负责把站点数据映射成模型；本地 ID 与身份校验集中在这里，避免各处重算。
@MainActor
@Observable
final class ExternalSourceRegistry {
    @ObservationIgnored private let settings: ExternalSourcesSettings
    @ObservationIgnored private let allocator: ExternalWorkIDAllocator
    @ObservationIgnored private var providers: [String: any ExternalSourceProvider] = [:]
    @ObservationIgnored private var retainedBrowsingViewModel: ExternalSourcesViewModel?

    init(settings: ExternalSourcesSettings) {
        self.settings = settings
        // 默认值表达式在非隔离上下文求值，因此分配器在主体内构造。
        self.allocator = ExternalWorkIDAllocator()
    }

    /// 注入分配器的内部构造路径，供测试固定起始号段。
    init(settings: ExternalSourcesSettings, allocator: ExternalWorkIDAllocator) {
        self.settings = settings
        self.allocator = allocator
    }

    /// 总开关开启且已注册至少一个来源时为 true。
    var isAvailable: Bool { settings.isEnabled && !providers.isEmpty }

    var enabledProviders: [any ExternalSourceProvider] {
        settings.orderedProviderIDs.compactMap { providers[$0] }
    }

    /// 按 `providerID|instanceID` 注册来源；同标识重复注册时后者覆盖。
    func register(_ provider: any ExternalSourceProvider) {
        providers["\(provider.descriptor.providerID)|\(provider.descriptor.instanceID)"] = provider
    }

    func provider(for mount: SourceMountIdentity) -> (any ExternalSourceProvider)? {
        guard settings.isEnabled else { return nil }
        return providers["\(mount.providerID)|\(mount.instanceID)"]
    }

    func provider(forProviderID providerID: String) -> (any ExternalSourceProvider)? {
        guard settings.isEnabled else { return nil }
        return providers[providerID]
    }

    /// 跨关闭复用常规外源网站浏览状态与列表缓存，避免每次重开重复请求站点。
    func browsingViewModel(settings: ExternalSourcesSettings) -> ExternalSourcesViewModel {
        if let retained = retainedBrowsingViewModel { return retained }
        let initial = settings.activeHomeProviderID ?? settings.orderedProviderIDs.first ?? ExternalSourceID.defaultProviderID
        let viewModel = ExternalSourcesViewModel(
            registry: self,
            settings: settings,
            initialProviderID: initial
        )
        retainedBrowsingViewModel = viewModel
        return viewModel
    }

    /// 播放与附件预览共用来源解析入口；关闭或替换来源后拒绝在途结果。
    func resolveMedia(for reference: SourceTrackRef) async throws -> ResolvedExternalMedia {
        try Task.checkCancellation()
        let descriptor = reference.work.descriptor
        guard let provider = provider(forProviderID: descriptor.identityKey),
              provider.descriptor == descriptor,
              !reference.rawTrackKey.isEmpty else {
            throw ExternalSourceError.providerUnavailable
        }
        do {
            let media = try await provider.resolveMedia(track: reference)
            try Task.checkCancellation()
            guard self.provider(forProviderID: descriptor.identityKey)?.descriptor == descriptor else {
                throw ExternalSourceError.providerUnavailable
            }
            return media
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            NeiroLogger(category: "ExternalSource").warning("外源媒体解析失败: \(descriptor.providerID)", detail: error.localizedDescription)
            throw error
        }
    }

    /// 为外源作品补齐本地 ID；provider 返回的 `Work` 在映射阶段不带有效 ID。
    /// 同一身份重复进入走同一 ID；身份不匹配或分配失败由调用方转为明确错误。
    func stampLocalID(_ work: Work, mount: SourceMountIdentity) -> Work? {
        guard work.sourceMount?.identityKey == mount.identityKey,
              let localID = allocator.localID(for: mount.identityKey) else { return nil }
        return work.withLocalID(localID)
    }

    /// 搜索结果整页补齐本地 ID，任一作品分配失败即整页失败，避免半页可用。
    func stampLocalIDs(_ works: [Work], mountFor: (Work) -> SourceMountIdentity?) -> [Work]? {
        var stamped: [Work] = []
        stamped.reserveCapacity(works.count)
        for work in works {
            guard let mount = mountFor(work),
                  let resolved = stampLocalID(work, mount: mount) else { return nil }
            stamped.append(resolved)
        }
        return stamped
    }
}
