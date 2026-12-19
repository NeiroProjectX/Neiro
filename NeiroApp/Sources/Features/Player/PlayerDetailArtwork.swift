import SwiftUI
import UIKit

/// 统一无远端封面时的站内兜底图选择（ASMRGay 与 RainyASMR 展示裁剪居中的站点图标，其余回退 NeiroLogo）。
enum ExternalFallbackArtwork {
    static func assetName(for mount: SourceMountIdentity?) -> String {
        guard let mount, mount.providerID == ExternalSourceID.alistProvider else {
            return "NeiroLogo"
        }
        switch mount.instanceID {
        case ExternalSourceID.alistGayInstance:
            return "AsmrGayLogo"
        case ExternalSourceID.alistRainyAsmrInstance:
            return "RainyAsmrLogo"
        default:
            return "NeiroLogo"
        }
    }

    static func image(for mount: SourceMountIdentity?) -> UIImage? {
        UIImage(named: assetName(for: mount)) ?? UIImage(named: "NeiroLogo")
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

    static func image(for track: AudioTrack) -> UIImage? {
        if let mount = track.sourceMount {
            return image(for: mount)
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
    var fallbackImage: UIImage? = nil
    var targetPointSize: CGSize? = nil
    var initialImage: RemoteImageSeed? = nil
    var onLoadedImage: (@MainActor (URL, UIImage) -> Void)? = nil

    private var resolvedFallbackImage: UIImage? {
        if let fallbackImage { return fallbackImage }
        return isExternal ? ExternalFallbackArtwork.image(for: fallbackSourceMount) : nil
    }

    var body: some View {
        if url == nil {
            GeometryReader { geo in
                ZStack {
                    if let logo = resolvedFallbackImage ?? ExternalFallbackArtwork.image(for: fallbackSourceMount) {
                        Image(uiImage: logo)
                            .resizable()
                            .interpolation(.high)
                            .aspectRatio(contentMode: .fill)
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
            viewportSize: controller.view.bounds.size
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
        }

        var endpoint: PlayerDetailArtworkEndpoint
        var lastRenderKey: RenderKey?
        init(endpoint: PlayerDetailArtworkEndpoint) { self.endpoint = endpoint }
    }
}
