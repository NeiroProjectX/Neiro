import Foundation


/// 端点选择及可用性期限的不可变快照，由设置 Store 推送供请求同步读取。
struct EndpointRoutingSnapshot: Sendable, Equatable {
    let selectionMode: EndpointSelectionMode
    /// 最近自动选择结果；手动模式下保留但不作为生效端点。
    let autoSelectedEndpointID: EndpointID?
    /// 按延迟排序的可用端点，追加在当前生效端点之后作为重试候选。
    let usableEndpoints: [EndpointID]
    /// 自动候选在解析时再次检查有效期；手动固定端点不受此期限限制。
    let validUntilByEndpoint: [EndpointID: Date]
    /// 快照推送时的参考时间；无健康快照时为 nil。
    let measuredAt: Date?

    var effectiveEndpointID: EndpointID? {
        selectionMode.pinnedEndpointID ?? autoSelectedEndpointID
    }
}

extension EndpointRoutingSnapshot {
    /// 无探测结果时的自动模式快照：可重放请求按规范顺序使用全部端点（主站首位）。
    static let empty = EndpointRoutingSnapshot(
        selectionMode: .auto,
        autoSelectedEndpointID: nil,
        usableEndpoints: [],
        validUntilByEndpoint: [:],
        measuredAt: nil
    )
}

/// 以锁保护路由快照与账户端点绑定，供网络请求同步解析，避免切换主 actor。
// SAFETY: snapshot 与 authority 的读写均持同一锁，向调用方返回值副本；唯一回调 clock 为 @Sendable。
final class EndpointRoutingPolicy: @unchecked Sendable {
    private let lock = NSLock()
    private var snapshot: EndpointRoutingSnapshot
    /// 账户请求固定到认证成功端点，直至退出或认证失效。
    private var authority: EndpointID?
    /// 用户主动切至自建 Kikoeru 服务器时的路由覆盖。
    private var selfHostedOverride: SelfHostedRouteOverride?
    private let clock: @Sendable () -> Date

    init(initial snapshot: EndpointRoutingSnapshot = .empty,
         clock: @escaping @Sendable () -> Date = { Date() }) {
        self.snapshot = snapshot
        self.clock = clock
    }

    func currentSnapshot() -> EndpointRoutingSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return snapshot
    }

    func update(_ snapshot: EndpointRoutingSnapshot) {
        lock.lock()
        defer { lock.unlock() }
        self.snapshot = snapshot
    }

    // MARK: - 账户 authority

    /// 绑定 AuthSession 已校验的认证端点，账户请求不受公开镜像选择影响。
    func bindAuthority(_ id: EndpointID) {
        lock.lock()
        defer { lock.unlock() }
        authority = id
    }

    /// 按规范化根地址绑定已知端点；未知端点不改变现有绑定。
    func bindAuthority(forEndpoint endpoint: APIEndpoint) {
        guard let id = EndpointID.id(for: endpoint) else { return }
        bindAuthority(id)
    }

    func clearAuthority() {
        lock.lock()
        defer { lock.unlock() }
        authority = nil
    }

    func currentAuthority() -> EndpointID? {
        lock.lock()
        defer { lock.unlock() }
        return authority
    }

    // MARK: - 自建服务器路由覆盖

    func updateSelfHostedOverride(_ override: SelfHostedRouteOverride?) {
        lock.lock()
        defer { lock.unlock() }
        selfHostedOverride = override
    }

    func currentSelfHostedOverride() -> SelfHostedRouteOverride? {
        lock.lock()
        defer { lock.unlock() }
        return selfHostedOverride
    }

    // MARK: - 候选解析

    /// 账户请求优先使用认证绑定；否则手动模式固定单端点，自动模式过滤过期候选。
    /// 仅允许重试的请求追加其他可用端点，保持延迟顺序。
    /// 无健康快照（冷启动或全部过期）时按规范顺序返回全部端点：主站在首位，
    /// 其余镜像作为灾备候选，避免主站不可达时回退链路退化为单点。
    func resolveCandidates(
        for capability: RequestCapability,
        ignoringSelfHostedOverride: Bool = false
    ) -> [APIEndpoint] {
        if !ignoringSelfHostedOverride, let custom = currentSelfHostedOverride() {
            return [custom.endpoint]
        }

        let snap = currentSnapshot()
        let now = clock()

        if capability.requiresAuth, let auth = currentAuthority() {
            return [auth.endpoint]
        }

        if let pinned = snap.selectionMode.pinnedEndpointID {
            return [pinned.endpoint]
        }

        func isValid(_ id: EndpointID) -> Bool {
            guard let validUntil = snap.validUntilByEndpoint[id] else { return false }
            return now < validUntil
        }

        if capability.allowsMirrorFallback {
            var result: [EndpointID] = []
            if let effective = snap.autoSelectedEndpointID, isValid(effective) {
                result.append(effective)
            }
            for id in snap.usableEndpoints where id != snap.autoSelectedEndpointID && isValid(id) {
                if !result.contains(id) { result.append(id) }
            }
            if result.isEmpty {
                return EndpointID.allEndpoints
            }
            return Array(result.prefix(4)).map { $0.endpoint }
        } else {
            if let effective = snap.autoSelectedEndpointID, isValid(effective) {
                return [effective.endpoint]
            }
            return [EndpointID.official.endpoint]
        }
    }

    // MARK: - 当前资源端点

    /// 解析公共资源 URL 的端点，不使用账户绑定。
    /// 手动端点始终生效，自动端点过期或缺失时返回 nil，供调用方回退初始地址。
    func resolveCurrentEndpointID() -> EndpointID? {
        guard currentSelfHostedOverride() == nil else { return nil }
        let snap = currentSnapshot()
        if let pinned = snap.selectionMode.pinnedEndpointID { return pinned }
        let now = clock()
        guard let effective = snap.autoSelectedEndpointID,
              let validUntil = snap.validUntilByEndpoint[effective],
              now < validUntil else { return nil }
        return effective
    }

    /// 返回当前生效的请求根地址（自建服务器优先于官方集群选择）。
    func resolveCurrentBaseURL() -> URL? {
        if let custom = currentSelfHostedOverride() {
            return custom.baseURL
        }
        return resolveCurrentEndpointID()?.endpoint.baseURL
    }
}
