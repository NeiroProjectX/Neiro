import SwiftUI
import UIKit

// MARK: - 作品外部链接

/// 集中构造作品站点与 DLsite 链接，校验来源标识和协议。
struct ExternalWorkLinks {
    let workID: Int?
    let displayID: String?
    let sourceURLString: String?
    /// 作品来源类型（source_type），用于构造完整路由 `/work/<id>/<source_type>/<source_id>`。
    /// Work 本身未携带该字段时传 nil，退回短路由或 `/work/<id>`。
    var sourceType: String? = nil
    /// 外源身份独立于作品页地址；来源未提供链接时也不能回退站内路由。
    var sourcePageURL: URL? = nil
    var isExternalSource = false
    var isSelfHostedSource = false
    var selfHostedBaseURL: URL? = nil

    /// 虚拟 ID 起点；落在该区间的整数 ID 必然是外部音源分配，不得构造 asmr.one 链接。
    static let externalIDFloor = 1_000_000_000

    /// 构造规范作品链接：外源返回其站点页，自建源使用自身服务器基址，其余使用 asmr.one 作品页。
    var canonicalURL: URL? {
        if isExternalSource { return Self.webURL(sourcePageURL) }
        if isSelfHostedSource {
            return Self.selfHostedWorkURL(baseURL: selfHostedBaseURL, workID: workID, sourcePageURL: sourcePageURL)
        }
        guard permitsAsmrOneLink else { return nil }
        let did = displayID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let rj = ExternalRJPattern.normalized(did) {
            return Self.asmrWorkURL(pathComponent: rj)
        }
        guard let wid = workID, wid > 0 else { return nil }
        return Self.asmrWorkURL(pathComponent: "\(wid)")
    }

    /// 按完整来源字段构造作品链接，字段不足时退回内部作品 ID。
    var canonicalURLFull: URL? {
        if isExternalSource { return Self.webURL(sourcePageURL) }
        if isSelfHostedSource {
            return Self.selfHostedWorkURL(baseURL: selfHostedBaseURL, workID: workID, sourcePageURL: sourcePageURL)
        }
        guard permitsAsmrOneLink else { return nil }
        let did = displayID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let short = Self.normalizedSourceId(did) {
            return Self.asmrWorkURL(pathComponent: short)
        }
        guard let wid = workID, wid > 0 else { return nil }
        let st = sourceType?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !st.isEmpty, !did.isEmpty {
            return Self.asmrWorkURL(pathComponent: "\(wid)/\(st)/\(did)")
        }
        return Self.asmrWorkURL(pathComponent: "\(wid)")
    }

    private var permitsAsmrOneLink: Bool {
        !isExternalSource && !isSelfHostedSource && (workID ?? 0) < Self.externalIDFloor
    }

    private static func selfHostedWorkURL(baseURL: URL?, workID: Int?, sourcePageURL: URL?) -> URL? {
        if let explicit = webURL(sourcePageURL) {
            return explicit
        }
        guard let base = webURL(baseURL) else { return nil }
        if let wid = workID, wid > 0 {
            return base.appendingPathComponent("work/\(wid)")
        }
        return base
    }

    private static func webURL(_ url: URL?) -> URL? {
        guard let url, let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host?.isEmpty == false else { return nil }
        return url
    }

    private static func normalizedSourceId(_ s: String) -> String? {
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.range(of: #"^(RJ|VJ|BJ)\d{6,8}$"#,
                            options: [.regularExpression, .caseInsensitive]) != nil else {
            return nil
        }
        return trimmed.uppercased()
    }

    private static func asmrWorkURL(pathComponent: String) -> URL? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "www.asmr.one"
        components.path = "/work/\(pathComponent)"
        return components.url
    }

    var dlsiteURL: URL? {
        if let value = sourceURLString?.trimmingCharacters(in: .whitespacesAndNewlines),
           let url = Self.webURL(URL(string: value)) {
            return url
        }
        guard isExternalSource || isSelfHostedSource else { return nil }
        if let code = ExternalRJPattern.normalizedCatalogCode(displayID ?? "") {
            let site: String
            switch code.prefix(2) {
            case "VJ": site = "pro"
            case "BJ": site = "books"
            default: site = "maniax"
            }
            return URL(string: "https://www.dlsite.com/\(site)/work/=/product_id/\(code).html")
        }
        return Work.dmmDoujinURL(for: displayID)
    }
}

// MARK: - 播放器菜单快照

/// 仅包含菜单身份数据的不可观察快照，避免播放进度触发菜单重建。
struct PlayerMenuSnapshot: Equatable {
    let workID: Int?
    let displayID: String?
    let sourceURLString: String?
    let hasCurrentWork: Bool
    /// 外部音源作品页；非空时分享与复制都指向该地址。
    var sourcePageURL: URL? = nil
    var isExternalSource = false
    var isLocalSource = false
    var isSelfHostedSource = false
    var selfHostedBaseURL: URL? = nil
    var isFromDirectoryTree = false
    var canJumpToDirectory = false
    var blocksWorkDetailNavigation = false
    var detailLoadError: String? = nil
    var hasAudioChapters = false

    private var links: ExternalWorkLinks {
        ExternalWorkLinks(workID: workID, displayID: displayID,
                          sourceURLString: sourceURLString,
                          sourcePageURL: sourcePageURL,
                          isExternalSource: isExternalSource || isLocalSource,
                          isSelfHostedSource: isSelfHostedSource,
                          selfHostedBaseURL: selfHostedBaseURL)
    }
    var canonicalURL: URL? { isLocalSource ? nil : links.canonicalURL }
    var dlsiteURL: URL? { links.dlsiteURL }
    var canViewDetail: Bool {
        !isFromDirectoryTree && !blocksWorkDetailNavigation && (hasCurrentWork || detailLoadError != nil)
    }
    var canViewDirectory: Bool {
        isFromDirectoryTree && canJumpToDirectory
    }
    var canCopy: Bool { canonicalURL != nil }
    var canShare: Bool { canonicalURL != nil }
    var canOpenDLSite: Bool { dlsiteURL != nil }

    /// 分享使用当前音轨已经确认的挂载信息，不依赖再次联网加载详情。
    static func current(
        track: AudioTrack?,
        work: Work?,
        detailLoadError: String? = nil,
        selfHostedBaseURL: URL? = nil
    ) -> Self {
        let request = PlayerWorkRequest(track: track)
        let matchingWork = work.flatMap { request?.matches($0) == true ? $0 : nil }
        let isDirectoryTrack = track?.isFromDirectoryTree == true
        if request?.isLocalSource == true {
            return Self(workID: track?.workId,
                        displayID: matchingWork?.sourceId ?? track?.sourceId,
                        sourceURLString: nil,
                        hasCurrentWork: matchingWork != nil,
                        isLocalSource: true,
                        isFromDirectoryTree: isDirectoryTrack,
                        detailLoadError: detailLoadError)
        }
        if request?.isExternalSource == true {
            let resolvedMount = matchingWork?.sourceMount ?? track?.sourceMount
            return Self(workID: track?.workId,
                        displayID: resolvedMount?.catalogRJ ?? track?.sourceId,
                        sourceURLString: matchingWork?.sourceUrl,
                        hasCurrentWork: matchingWork != nil,
                        sourcePageURL: resolvedMount?.sourcePageURL,
                        isExternalSource: true,
                        isFromDirectoryTree: isDirectoryTrack,
                        canJumpToDirectory: isDirectoryTrack && resolvedMount != nil,
                        detailLoadError: detailLoadError,
                        hasAudioChapters: SourceAudioChaptersRequest(work: matchingWork, track: track) != nil)
        }
        let isSelfHosted = (track?.mediaRoute.isSelfHosted == true) || (selfHostedBaseURL != nil)
        let resolvedCatalogCode = matchingWork?.sourceId ?? track?.sourceId
        let effectiveSelfHostedDisplayID: String? = {
            if let sid = resolvedCatalogCode?.trimmingCharacters(in: .whitespacesAndNewlines), !sid.isEmpty {
                return sid
            }
            if let wid = track?.workId, Work.isRealCatalogIdentity(workID: wid, sourceId: nil) {
                return String(format: "RJ%08d", wid)
            }
            return nil
        }()
        let isCatalogSelfHosted = matchingWork?.hasFormalCatalogIdentity
            ?? Work.isFormalCatalogIdentity(
                workID: track?.workId,
                sourceId: resolvedCatalogCode,
                hasStructuredMetadata: track?.hasStructuredCatalogSignal ?? false
            )
        let blocksDetail = isDirectoryTrack || (isSelfHosted && !isCatalogSelfHosted)
        return Self(workID: track?.workId,
                    displayID: matchingWork?.displayId ?? effectiveSelfHostedDisplayID ?? track?.sourceId,
                    sourceURLString: matchingWork?.sourceUrl,
                    hasCurrentWork: matchingWork != nil,
                    isSelfHostedSource: isSelfHosted,
                    selfHostedBaseURL: selfHostedBaseURL,
                    isFromDirectoryTree: isDirectoryTrack,
                    canJumpToDirectory: isDirectoryTrack && isSelfHosted,
                    blocksWorkDetailNavigation: blocksDetail,
                    detailLoadError: detailLoadError)
    }

    var accessibilityValueString: String {
        let did = displayID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !did.isEmpty { return "当前作品 \(did)" }
        if let wid = workID, wid > 0 { return "当前作品 ID \(wid)" }
        return ""
    }
}

// MARK: - 播放器紧凑菜单

/// 展示作品快照对应的播放菜单，详情与分享的呈现交给播放器宿主。
struct NativePlayerMenuButton: View {
    let snapshot: PlayerMenuSnapshot
    var tint: Color = NeiroTheme.mediaSecondary
    let onViewDetail: () -> Void
    let onViewChapters: () -> Void
    let onShare: (URL) -> Void
    var onViewDirectory: (() -> Void)? = nil
    var onManageSubtitles: (() -> Void)? = nil
    var onOpenHalfSheet: (() -> Void)? = nil
    var onExportPoster: (() -> Void)? = nil

    var body: some View {
        if let onOpenHalfSheet {
            Button(action: onOpenHalfSheet) {
                menuLabel
            }
            .buttonStyle(.plain)
            .accessibilityLabel("更多操作")
            .accessibilityValue(snapshot.accessibilityValueString)
        } else {
            compactMenu
        }
    }

    private var menuLabel: some View {
        Image(systemName: "ellipsis")
            .font(.system(size: 22, weight: .medium))
            .foregroundStyle(tint)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
    }

    private var compactMenu: some View {
        NeiroCompactMenu {
            if let error = snapshot.detailLoadError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
            }
            if snapshot.hasAudioChapters {
                NeiroMenuButton("音频章节", systemImage: "list.bullet.indent") {
                    onViewChapters()
                }
            }
            if let onManageSubtitles {
                NeiroMenuButton("选择字幕", systemImage: "captions.bubble", action: onManageSubtitles)
            }
            if snapshot.canViewDirectory, let onViewDirectory {
                NeiroMenuButton("查看作品目录", systemImage: "folder", action: onViewDirectory)
            } else if !snapshot.blocksWorkDetailNavigation && !snapshot.isFromDirectoryTree {
                NeiroMenuButton(snapshot.detailLoadError == nil ? LocalizedStringKey("查看作品页面") : LocalizedStringKey("重试加载作品页面"),
                                systemImage: "arrow.up.forward.app") {
                    onViewDetail()
                }
                .disabled(!snapshot.canViewDetail)
            }
            if !snapshot.isExternalSource && !snapshot.isFromDirectoryTree && !snapshot.blocksWorkDetailNavigation && snapshot.hasCurrentWork, let onExportPoster {
                NeiroMenuButton("生成海报", systemImage: "photo.artframe") {
                    onExportPoster()
                }
            }
            NeiroMenuButton("复制作品链接", systemImage: "doc.on.doc") {
                if let url = snapshot.canonicalURL {
                    ClipboardFeedback.copy(url.absoluteString, message: "已复制链接")
                }
            }
            .disabled(!snapshot.canCopy)
            NeiroMenuButton("分享网站链接", systemImage: "square.and.arrow.up") {
                if let url = snapshot.canonicalURL { onShare(url) }
            }
            .disabled(!snapshot.canShare)
            let externalLinkTitle = snapshot.dlsiteURL?.host?.contains("dmm.co.jp") == true ? "在 DMM 查看" : "在 DLsite 查看"
            NeiroMenuButton(LocalizedStringKey(externalLinkTitle), systemImage: "safari") {
                if let url = snapshot.dlsiteURL { UIApplication.shared.open(url) }
            }
            .disabled(!snapshot.canOpenDLSite)
        } label: {
            menuLabel
        }
        .accessibilityLabel("更多操作")
        .accessibilityValue(snapshot.accessibilityValueString)
    }
}

/// 使用系统分享面板分享作品链接。
struct NeiroLinkShareSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        controller.view.tintColor = .systemBlue
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {
        controller.view.tintColor = .systemBlue
    }
}
