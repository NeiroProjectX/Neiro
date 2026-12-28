import SwiftUI
import UIKit

/// 统一无远端封面时的站内兜底图选择（ASMRGay 与 RainyASMR 展示裁剪居中的站点图标，其余回退 NeiroLogo）。
enum ExternalFallbackArtwork {
    static func assetName(forProviderID providerID: String, instanceID: String) -> String {
        guard providerID == ExternalSourceID.alistProvider else {
            return "NeiroLogo"
        }
        switch instanceID {
        case ExternalSourceID.alistGayInstance:
            return "AsmrGayLogo"
        case ExternalSourceID.alistRainyAsmrInstance:
            return "RainyAsmrLogo"
        default:
            return "NeiroLogo"
        }
    }

    static func image(forProviderID providerID: String, instanceID: String) -> UIImage? {
        UIImage(named: assetName(forProviderID: providerID, instanceID: instanceID)) ?? UIImage(named: "NeiroLogo")
    }

    static func image(forSiteCode code: String) -> UIImage? {
        switch code.uppercased() {
        case "AG":
            return UIImage(named: "AsmrGayLogo") ?? UIImage(named: "NeiroLogo")
        case "RA":
            return UIImage(named: "RainyAsmrLogo") ?? UIImage(named: "NeiroLogo")
        default:
            return UIImage(named: "NeiroLogo")
        }
    }

    static func image(for mount: SourceMountIdentity?) -> UIImage? {
        guard let mount else { return UIImage(named: "NeiroLogo") }
        return image(forProviderID: mount.providerID, instanceID: mount.instanceID)
    }

    static func image(for work: Work) -> UIImage? {
        if let mount = work.sourceMount {
            return image(for: mount)
        }
        if work.isLocalImported {
            return UIImage(named: "NeiroLogo")
        }
        return nil
    }

    /// 供外源卡片/列表使用：仅当原站确认已删除（或目录站点品牌图）才展示本地徽标，未过盾缺图保持干净暗底渐变占位。
    static func cardFallbackImage(for work: Work, isSourceRemoved: Bool = false) -> UIImage? {
        if isSourceRemoved {
            return UIImage(named: "NeiroLogo")
        }
        if let mount = work.sourceMount {
            if ExternalSourceID.isDirectoryProvider(providerID: mount.providerID) {
                return image(for: mount)
            }
            return nil
        }
        if work.isLocalImported {
            return UIImage(named: "NeiroLogo")
        }
        return nil
    }

    /// 自建服务器纯文件树无作品封面时，优先使用该网站自身的 Favicon / 站标，拉取不到时回退 `NeiroLogo`（严禁使用个人上传头像）。
    @MainActor
    static func selfHostedDirectoryFallbackImage(serverID: UUID?) -> UIImage? {
        if let siteIcon = SelfHostedFaviconResolver.shared.cachedOrTriggerLoad(forServerID: serverID) {
            return siteIcon
        }
        return UIImage(named: "NeiroLogo")
    }

    /// 供个人库、继续收听与文件树曲目列表统一读取兜底封面。
    @MainActor
    static func trackRowFallbackImage(for record: LocalFileTreeTrackRecord) -> UIImage? {
        if record.isSourceRemoved {
            return UIImage(named: "NeiroLogo")
        }
        if record.scopeKey == "external" {
            return image(forProviderID: record.providerID, instanceID: record.instanceID)
        }
        let serverID: UUID? = {
            if record.scopeKey.hasPrefix("selfhosted_") {
                return UUID(uuidString: String(record.scopeKey.dropFirst("selfhosted_".count)))
            }
            return SelfHostedServerStore.shared.activeServer?.id
        }()
        return selfHostedDirectoryFallbackImage(serverID: serverID)
    }

    @MainActor
    static func image(for track: AudioTrack) -> UIImage? {
        if let mount = track.sourceMount {
            return image(for: mount)
        }
        if track.mediaRoute.isSelfHosted, track.isFromDirectoryTree {
            let routedServerID = track.selfHostedServerID
                ?? track.streamUrl
                    .flatMap(URL.init(string:))
                    .flatMap { SelfHostedServerStore.shared.routeOverride(forURL: $0)?.serverID }
                ?? SelfHostedServerStore.shared.activeServer?.id
            return selfHostedDirectoryFallbackImage(serverID: routedServerID)
        }
        if track.mediaRoute.isLocal {
            return UIImage(named: "NeiroLogo")
        }
        return nil
    }
}

/// 详情与播放器共用裁剪策略，避免外源封面在两个界面中留白不同。
struct WorkArtworkImage: View {
    let url: URL?
    let isExternal: Bool
    var fallbackSourceMount: SourceMountIdentity? = nil
    var isSourceRemoved: Bool = false
    var fallbackImage: UIImage? = nil
    var targetPointSize: CGSize? = nil
    var initialImage: RemoteImageSeed? = nil
    var reloadToken: Int = 0
    var onLoadedImage: (@MainActor (URL, UIImage) -> Void)? = nil

    private var resolvedFallbackImage: UIImage? {
        if let fallbackImage { return fallbackImage }
        if isSourceRemoved { return UIImage(named: "NeiroLogo") }
        guard isExternal, let fallbackSourceMount else { return nil }
        if ExternalSourceID.isDirectoryProvider(providerID: fallbackSourceMount.providerID) {
            return ExternalFallbackArtwork.image(for: fallbackSourceMount)
        }
        return nil
    }

    var body: some View {
        if url == nil {
            GeometryReader { geo in
                ZStack {
                    if let logo = resolvedFallbackImage {
                        Image(uiImage: logo)
                            .resizable()
                            .interpolation(.high)
                            .aspectRatio(contentMode: isSourceRemoved ? .fit : .fill)
                            .padding(isSourceRemoved ? geo.size.width * 0.24 : 0)
                            .opacity(isSourceRemoved ? 0.65 : 1.0)
                            .frame(width: geo.size.width, height: geo.size.height)
                            .clipped()
                    } else {
                        LinearGradient(
                            colors: [
                                Color(red: 26/255, green: 25/255, blue: 30/255),
                                Color(red: 16/255, green: 15/255, blue: 19/255)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                        .overlay {
                            Image(systemName: "waveform")
                                .font(.system(size: 48, weight: .bold))
                                .foregroundStyle(NeiroTheme.accentCrimson.opacity(0.85))
                        }
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
            }
            .clipped()
        } else {
            RemoteImage(url: url, contentMode: .fill,
                        targetPointSize: targetPointSize,
                        initialImage: initialImage,
                        reloadToken: reloadToken,
                        fallbackImage: resolvedFallbackImage,
                        adaptiveBackdropForExtremeAspect: true,
                        onLoadedImage: onLoadedImage)
        }
    }
}

/// 仅在所属封面与请求仍匹配时提供图像和自有宿主，避免切轨后连接到另一作品。
@MainActor
final class PlayerDetailArtworkEndpoint {
    private(set) weak var view: UIView?
    private(set) var workID: Int?
    private(set) var url: URL?
    private(set) var image: UIImage?
    private(set) var cornerRadius: CGFloat = 0

    func attach(_ view: UIView, workID: Int?, url: URL?, cornerRadius: CGFloat) {
        if self.url != url { image = nil }
        self.view = view
        self.workID = workID
        self.url = url
        self.cornerRadius = cornerRadius
    }

    func detach(_ view: UIView) {
        guard self.view === view else { return }
        self.view = nil
    }

    func receive(_ image: UIImage, from url: URL) {
        guard self.url == url else { return }
        self.image = image
    }

    func capture(workID: Int, url: URL?) -> PlayerDetailArtworkSnapshot? {
        guard self.workID == workID, self.url == url, let url, let image,
              let view, view.window != nil, Self.isUsable(view.bounds) else { return nil }
        return PlayerDetailArtworkSnapshot(workID: workID, url: url, image: image, source: self)
    }

    static func isUsable(_ rect: CGRect) -> Bool {
        rect.origin.x.isFinite && rect.origin.y.isFinite
            && rect.size.width.isFinite && rect.size.height.isFinite
            && rect.size.width > 0 && rect.size.height > 0
    }
}

/// 请求拥有封面图像；来源端点保持弱引用，不延长播放器生命周期。
@MainActor
final class PlayerDetailArtworkSnapshot {
    let workID: Int
    let url: URL
    let image: UIImage
    weak var source: PlayerDetailArtworkEndpoint?
    let destination = PlayerDetailArtworkEndpoint()

    init(workID: Int, url: URL, image: UIImage, source: PlayerDetailArtworkEndpoint) {
        self.workID = workID
        self.url = url
        self.image = image
        self.source = source
    }
}

private struct PlayerDetailArtworkKey: EnvironmentKey {
    static let defaultValue: PlayerDetailArtworkSnapshot? = nil
}

extension EnvironmentValues {
    var playerDetailArtwork: PlayerDetailArtworkSnapshot? {
        get { self[PlayerDetailArtworkKey.self] }
        set { self[PlayerDetailArtworkKey.self] = newValue }
    }
}

/// 将封面限制在自有 UIKit 宿主内，转场可同步隐藏原图而无需寻找 SwiftUI 私有视图。
struct PlayerDetailArtworkHost<Content: View>: UIViewControllerRepresentable {
    let endpoint: PlayerDetailArtworkEndpoint
    let workID: Int?
    let url: URL?
    let cornerRadius: CGFloat
    var renderIdentity: String = ""
    let backgroundColor: UIColor
    @ViewBuilder let content: Content

    func makeUIViewController(context: Context) -> UIHostingController<AnyView> {
        let controller = UIHostingController(rootView: AnyView(EmptyView()))
        controller.safeAreaRegions = []
        updateUIViewController(controller, context: context)
        return controller
    }

    func updateUIViewController(_ controller: UIHostingController<AnyView>, context: Context) {
        let isDark = context.environment.colorScheme == .dark
        controller.overrideUserInterfaceStyle = isDark ? .dark : .light
        controller.view.backgroundColor = backgroundColor
        controller.view.layer.cornerRadius = cornerRadius
        controller.view.layer.cornerCurve = .continuous
        controller.view.clipsToBounds = true
        endpoint.attach(controller.view, workID: workID, url: url, cornerRadius: cornerRadius)
        context.coordinator.endpoint = endpoint
        // 仅封面身份、外观或来源上下文变化时更新宿主 rootView，避免播放进度刷新与展开动画帧反复重建封面子树导致闪烁。
        let key = Coordinator.RenderKey(
            workID: workID,
            url: url,
            isDark: isDark,
            sourceContext: context.environment.sourceRequestContext,
            cornerRadius: cornerRadius,
            renderIdentity: renderIdentity,
            viewportSize: controller.view.bounds.size,
            faviconRevision: url == nil ? SelfHostedFaviconResolver.shared.revision : 0
        )
        if context.coordinator.lastRenderKey != key {
            context.coordinator.lastRenderKey = key
            controller.rootView = AnyView(content.environment(\.self, context.environment))
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiViewController: UIHostingController<AnyView>,
                     context: Context) -> CGSize? {
        guard let width = proposal.width, let height = proposal.height,
              width.isFinite, height.isFinite, width > 0, height > 0 else { return nil }
        return CGSize(width: width, height: height)
    }

    func makeCoordinator() -> Coordinator { Coordinator(endpoint: endpoint) }

    static func dismantleUIViewController(_ controller: UIHostingController<AnyView>, coordinator: Coordinator) {
        coordinator.endpoint.detach(controller.view)
    }

    @MainActor
    final class Coordinator {
        struct RenderKey: Equatable {
            let workID: Int?
            let url: URL?
            let isDark: Bool
            let sourceContext: SourceRequestContext
            let cornerRadius: CGFloat
            let renderIdentity: String
            let viewportSize: CGSize
            let faviconRevision: UInt64
        }

        var endpoint: PlayerDetailArtworkEndpoint
        var lastRenderKey: RenderKey?
        init(endpoint: PlayerDetailArtworkEndpoint) { self.endpoint = endpoint }
    }
}

/// 解析并缓存自建网站自身的网页图标（`<link rel="*icon*">` / `apple-touch-icon.png` / `favicon.ico`），
/// 供无作品封面的自建目录单曲优先展示原站图标，绝不混用用户个人头像。
@MainActor
@Observable
final class SelfHostedFaviconResolver {
    static let shared = SelfHostedFaviconResolver()

    private(set) var revision: UInt64 = 0
    private(set) var iconsByCacheKey: [String: UIImage] = [:]
    @ObservationIgnored private var startedCacheKeys: [String: Date] = [:]

    @ObservationIgnored private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 6
        config.timeoutIntervalForResource = 10
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        return AppNetworkSessions.shared.make(configuration: config)
    }()

    func cachedOrTriggerLoad(forServerID serverID: UUID?) -> UIImage? {
        guard let serverID,
              let server = SelfHostedServerStore.shared.servers.first(where: { $0.id == serverID }),
              let baseURL = server.baseURL else {
            return nil
        }
        let cacheKey = "\(serverID.uuidString)|\(baseURL.absoluteString)"
        if let cached = iconsByCacheKey[cacheKey] {
            return cached
        }
        let now = Date()
        let shouldStart: Bool = {
            guard let startedAt = startedCacheKeys[cacheKey] else { return true }
            return now.timeIntervalSince(startedAt) >= 60
        }()
        if shouldStart {
            startedCacheKeys[cacheKey] = now
            let override = SelfHostedServerStore.shared.routeOverride(forURL: baseURL)
            let headers = override?.additionalHeaders ?? [:]
            let session = self.session
            Task { @MainActor [weak self] in
                await self?.loadOrFetchIcon(
                    cacheKey: cacheKey,
                    serverID: serverID,
                    baseURL: baseURL,
                    headers: headers,
                    session: session
                )
            }
        }
        return nil
    }

    private func loadOrFetchIcon(
        cacheKey: String,
        serverID: UUID,
        baseURL: URL,
        headers: [String: String],
        session: URLSession
    ) async {
        let baseURLString = baseURL.absoluteString
        let diskData = await Task.detached(priority: .utility) {
            Self.readCachedIconData(serverID: serverID, expectedBaseURL: baseURLString)
        }.value
        if let diskData, let diskImage = UIImage(data: diskData), diskImage.size.width >= 16 {
            iconsByCacheKey[cacheKey] = diskImage
            revision &+= 1
            return
        }

        let fetchedData = await Self.fetchBestIconData(baseURL: baseURL, headers: headers, session: session)
        guard let fetchedData, let decoded = UIImage(data: fetchedData), decoded.size.width >= 16 else {
            return
        }
        iconsByCacheKey[cacheKey] = decoded
        revision &+= 1
        let pngData = decoded.pngData() ?? fetchedData
        await Task.detached(priority: .utility) {
            Self.writeCachedIconData(pngData, serverID: serverID, baseURLString: baseURLString)
        }.value
    }

    nonisolated private static func cacheDirectory() -> URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("SelfHostedSiteIcons", isDirectory: true)
    }

    nonisolated private static func readCachedIconData(serverID: UUID, expectedBaseURL: String) -> Data? {
        guard let dir = cacheDirectory() else { return nil }
        let metaURL = dir.appendingPathComponent("\(serverID.uuidString).url", isDirectory: false)
        let imgURL = dir.appendingPathComponent("\(serverID.uuidString).png", isDirectory: false)
        guard let recordedURL = try? String(contentsOf: metaURL, encoding: .utf8),
              recordedURL == expectedBaseURL else {
            return nil
        }
        return try? Data(contentsOf: imgURL, options: .mappedIfSafe)
    }

    nonisolated private static func writeCachedIconData(_ data: Data, serverID: UUID, baseURLString: String) {
        guard let dir = cacheDirectory() else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let metaURL = dir.appendingPathComponent("\(serverID.uuidString).url", isDirectory: false)
        let imgURL = dir.appendingPathComponent("\(serverID.uuidString).png", isDirectory: false)
        try? baseURLString.data(using: .utf8)?.write(to: metaURL, options: .atomic)
        try? data.write(to: imgURL, options: .atomic)
    }

    nonisolated private static func fetchBestIconData(
        baseURL: URL,
        headers: [String: String],
        session: URLSession
    ) async -> Data? {
        var candidates: [URL] = []

        if let html = await fetchHTMLSnippet(url: baseURL, headers: headers, session: session) {
            candidates.append(contentsOf: extractIconURLs(fromHTML: html, baseURL: baseURL))
        }

        if let apple = SelfHostedServerStore.resolveURLString("apple-touch-icon.png", against: baseURL) {
            candidates.append(apple)
        }
        if let originRoot = originRootURL(for: baseURL) {
            if let rootApple = URL(string: "apple-touch-icon.png", relativeTo: originRoot)?.absoluteURL {
                candidates.append(rootApple)
            }
            if let rootPng = URL(string: "favicon.png", relativeTo: originRoot)?.absoluteURL {
                candidates.append(rootPng)
            }
            if let rootIco = URL(string: "favicon.ico", relativeTo: originRoot)?.absoluteURL {
                candidates.append(rootIco)
            }
        }
        if let png = SelfHostedServerStore.resolveURLString("favicon.png", against: baseURL) {
            candidates.append(png)
        }
        if let ico = SelfHostedServerStore.resolveURLString("favicon.ico", against: baseURL) {
            candidates.append(ico)
        }

        var seen = Set<String>()
        let uniqueCandidates = candidates.filter { seen.insert($0.absoluteString).inserted }.prefix(8)
        for url in uniqueCandidates {
            if Task.isCancelled { return nil }
            var req = URLRequest(url: url)
            SourceRequestContext.selfHosted(headers: headers).apply(to: &req)
            do {
                let (data, response) = try await AppNetworkSessions.shared.current(session, bypassProxy: true).data(for: req)
                guard let http = response as? HTTPURLResponse,
                      (200..<300).contains(http.statusCode),
                      !data.isEmpty,
                      data.count <= 2_000_000 else {
                    continue
                }
                if let contentType = http.value(forHTTPHeaderField: "Content-Type")?.lowercased(),
                   contentType.contains("text/html") || contentType.contains("image/svg") {
                    continue
                }
                return data
            } catch {
                continue
            }
        }
        return nil
    }

    nonisolated private static func fetchHTMLSnippet(
        url: URL,
        headers: [String: String],
        session: URLSession
    ) async -> String? {
        var req = URLRequest(url: url)
        SourceRequestContext.selfHosted(headers: headers).apply(to: &req)
        do {
            let (data, response) = try await AppNetworkSessions.shared.current(session, bypassProxy: true).data(for: req)
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode),
                  !data.isEmpty else {
                return nil
            }
            if let ct = http.value(forHTTPHeaderField: "Content-Type")?.lowercased(),
               !ct.contains("html") && !ct.contains("text/plain") {
                return nil
            }
            let prefix = data.prefix(65_536)
            return String(data: prefix, encoding: .utf8) ?? String(data: prefix, encoding: .ascii)
        } catch {
            return nil
        }
    }

    nonisolated private static func originRootURL(for url: URL) -> URL? {
        var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        comps?.path = "/"
        comps?.query = nil
        comps?.fragment = nil
        return comps?.url
    }

    nonisolated private static func extractIconURLs(fromHTML html: String, baseURL: URL) -> [URL] {
        guard let linkRegex = try? NSRegularExpression(pattern: "<link\\b[^>]*>", options: [.caseInsensitive]),
              let relRegex = try? NSRegularExpression(pattern: "\\brel\\s*=\\s*[\"']([^\"']+)[\"']", options: [.caseInsensitive]),
              let hrefRegex = try? NSRegularExpression(pattern: "\\bhref\\s*=\\s*[\"']([^\"']+)[\"']", options: [.caseInsensitive]) else {
            return []
        }
        let nsHTML = html as NSString
        let matches = linkRegex.matches(in: html, range: NSRange(location: 0, length: nsHTML.length))
        var appleLinks: [URL] = []
        var rasterLinks: [URL] = []
        var otherLinks: [URL] = []

        for match in matches {
            let tag = nsHTML.substring(with: match.range)
            let nsTag = tag as NSString
            let fullRange = NSRange(location: 0, length: nsTag.length)
            guard let relMatch = relRegex.firstMatch(in: tag, range: fullRange),
                  let hrefMatch = hrefRegex.firstMatch(in: tag, range: fullRange) else {
                continue
            }
            let rel = nsTag.substring(with: relMatch.range(at: 1)).lowercased()
            guard rel.contains("icon") else { continue }
            let href = nsTag.substring(with: hrefMatch.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !href.isEmpty,
                  !href.lowercased().hasSuffix(".svg"),
                  let resolved = SelfHostedServerStore.resolveURLString(href, against: baseURL) else {
                continue
            }
            if rel.contains("apple-touch-icon") {
                appleLinks.append(resolved)
            } else if href.lowercased().contains(".png") || href.lowercased().contains(".webp") {
                rasterLinks.append(resolved)
            } else {
                otherLinks.append(resolved)
            }
        }
        return appleLinks + rasterLinks + otherLinks
    }
}
