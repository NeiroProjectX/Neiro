import SwiftUI

// MARK: - 来源请求上下文

/// 外源请求所需的来源信息；由视图树注入，避免按 Host 猜测或全局复用 asmr.one 的请求头。
struct SourceRequestContext: Hashable, Sendable {
    let userAgent: String
    /// asmr.one 媒体需要站点 Referer；外部音源不使用该头。
    let referer: String?
    let additionalHeaders: [String: String]

    /// asmr.one 内容使用的固定上下文，与既有请求头保持一致。
    static let asmrOne = SourceRequestContext(
        userAgent: APIClient.browserUserAgent,
        referer: AudioPlayerService.asmrOneReferer,
        additionalHeaders: [:])

    /// 外部音源内容使用的中性上下文：不携带 asmr.one 的 Referer。
    static let external = SourceRequestContext(
        userAgent: ExternalSourceRequestFactory.userAgent,
        referer: nil,
        additionalHeaders: [:])

    /// 自建 Kikoeru 服务器上下文：附带服务器所需鉴权与反代头，不携带官方站点 Referer。
    static func selfHosted(headers: [String: String]) -> SourceRequestContext {
        SourceRequestContext(
            userAgent: "Neiro",
            referer: nil,
            additionalHeaders: headers
        )
    }

    var isSelfHosted: Bool {
        userAgent == "Neiro" && referer == nil
    }

    /// 将来源上下文写入请求头；若 `additionalHeaders` 包含同名键会覆盖既有字段。
    func apply(to request: inout URLRequest) {
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(referer, forHTTPHeaderField: "Referer")
        for (key, value) in additionalHeaders {
            request.setValue(value, forHTTPHeaderField: key)
        }
    }

    /// 长度前缀使任意请求头值都不会与相邻字段拼出相同的缓存身份。
    fileprivate var cacheIdentity: String {
        let fields = [userAgent, referer.map { "1\($0)" } ?? "0"]
            + additionalHeaders.sorted { $0.key < $1.key }.flatMap { [$0.key, $0.value] }
        return fields.map { "\($0.utf8.count):\($0)" }.joined()
    }
}

extension APIOriginRoute {
    /// 生成与来源路由匹配的请求头上下文，避免跨站切源后携带错误的站点 Referer 或自建凭证。
    var sourceRequestContext: SourceRequestContext {
        switch self {
        case .official:
            return .asmrOne
        case .selfHosted(let routeOverride):
            return .selfHosted(headers: routeOverride.additionalHeaders)
        }
    }
}

/// 同一图片 URL 在不同来源上下文中必须重新加载，并使用各自的缓存。
struct SourceImageRequest: Hashable, Sendable {
    let url: URL?
    let context: SourceRequestContext

    var cacheIdentity: String {
        let address = url?.absoluteString ?? "nil"
        // 保留官方图片的既有缓存键；外源内容进入独立命名空间。
        if context == .asmrOne { return address }
        return "source:\(context.cacheIdentity)|url:\(address)"
    }
}

extension AudioTrack {
    /// 封面不继承音频签名头，也不依赖播放器所在页面的来源环境。
    var imageRequestContext: SourceRequestContext {
        switch mediaRoute {
        case .asmrOne, .local: return .asmrOne
        case .external: return .external
        case .selfHosted(let headers): return .selfHosted(headers: headers)
        }
    }

    /// 供主视图树与浮层在主隔离读取实时自建凭据头（兼容冷启动恢复、旧待命快照及切源后常驻播放）。
    @MainActor
    var liveImageRequestContext: SourceRequestContext {
        liveImageRequestContext(using: .shared)
    }

    @MainActor
    func liveImageRequestContext(using serverStore: SelfHostedServerStore) -> SourceRequestContext {
        if !mediaRoute.isLocal && !mediaRoute.isExternal {
            let candidateURL = artworkUrl.flatMap(URL.init(string:)) ?? streamUrl.flatMap(URL.init(string:))
            if let matched = serverStore.routeOverride(forURL: candidateURL) {
                let headers = matched.additionalHeaders
                if !headers.isEmpty || mediaRoute.headers.isEmpty || !mediaRoute.isSelfHosted {
                    return .selfHosted(headers: headers)
                }
            }
            if case .selfHosted(let headers) = mediaRoute, headers.isEmpty {
                return serverStore.activeImageRequestContext
            }
        }
        return imageRequestContext
    }
}

// MARK: - 环境注入

private struct SourceRequestContextKey: EnvironmentKey {
    static let defaultValue: SourceRequestContext = .asmrOne
}

extension EnvironmentValues {
    /// 当前视图树内容所属来源的请求上下文；默认 asmr.one，外源入口在子树根覆盖。
    var sourceRequestContext: SourceRequestContext {
        get { self[SourceRequestContextKey.self] }
        set { self[SourceRequestContextKey.self] = newValue }
    }
}
