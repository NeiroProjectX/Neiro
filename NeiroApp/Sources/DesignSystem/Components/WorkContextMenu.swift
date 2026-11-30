import SwiftUI
import UIKit

/// 同一张卡片持有来源与预览的实际封面视图，不依赖两种排版的整体高度。
@MainActor
final class WorkMenuArtworkTransition {
    weak var source: UIView?
    weak var preview: UIView?
}

private struct WorkMenuArtworkTransitionKey: EnvironmentKey {
    static let defaultValue: WorkMenuArtworkTransition? = nil
}

extension EnvironmentValues {
    var workMenuArtworkTransition: WorkMenuArtworkTransition? {
        get { self[WorkMenuArtworkTransitionKey.self] }
        set { self[WorkMenuArtworkTransitionKey.self] = newValue }
    }
}

struct WorkMenuArtworkAnchor: UIViewRepresentable {
    let transition: WorkMenuArtworkTransition
    let isPreview: Bool

    func makeUIView(context: Context) -> WorkMenuArtworkAnchorView {
        WorkMenuArtworkAnchorView()
    }

    func updateUIView(_ view: WorkMenuArtworkAnchorView, context: Context) {
        view.transition = transition
        view.isPreview = isPreview
        view.registerIfVisible()
    }
}

final class WorkMenuArtworkAnchorView: UIView {
    weak var transition: WorkMenuArtworkTransition?
    var isPreview = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        registerIfVisible()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        registerIfVisible()
    }

    func registerIfVisible() {
        // ViewThatFits 会测量未采用的候选项；只有实际进入窗口的封面才能覆盖转场锚点。
        guard window != nil, !bounds.isEmpty else { return }
        if isPreview { transition?.preview = self }
        else { transition?.source = self }
    }
}

extension View {
    /// 内容须无独立点按入口；长按与点按只允许一个成功，滚动仍由父容器仲裁。
    func neiroContextActivation(onOpen: (() -> Void)? = nil,
                               minimumDuration: Double = 0.45,
                               onLongPress: @escaping () -> Void) -> some View {
        modifier(NeiroContextActivationModifier(onOpen: onOpen, minimumDuration: minimumDuration,
                                               onLongPress: onLongPress))
    }
}

/// 文件名、实体与作品按钮共用一次手势仲裁，不向父视图安装触摸拦截层。
private struct NeiroContextActivationModifier: ViewModifier {
    let onOpen: (() -> Void)?
    let minimumDuration: Double
    let onLongPress: () -> Void

    private var longPress: some Gesture<Bool> {
        LongPressGesture(minimumDuration: minimumDuration, maximumDistance: 10)
    }

    func body(content: Content) -> some View {
        Group {
            if let onOpen {
                content.contentShape(Rectangle())
                    .gesture(longPress.exclusively(before: TapGesture()).onEnded { result in
                        switch result {
                        case .first(true): onLongPress()
                        case .second: onOpen()
                        default: break
                        }
                    })
            } else {
                content.contentShape(Rectangle())
                    .gesture(longPress.onEnded { if $0 { onLongPress() } })
            }
        }
    }
}

/// 作品显示当前页面的一次纯模糊采样，文字菜单只轻微压暗；转场期间延后外观更新。
final class WorkMenuBackdropView: UIView {
    static let textDimmingAlpha: CGFloat = 0.14
    private var reduceTransparency = false
    private var style = NeiroMenuPresentationStyle.work
    private var isTransitioning = false
    private var isVisible = true
    private let pageImageView = UIImageView()
    private var pageFrames: [UIImage] = []
    private static let blurAnimationKey = "neiro.pageBlur"
    private weak var sourceWindow: UIWindow?
    var pageImage: UIImage? { pageImageView.image }
    var pageImageOpacity: CGFloat { pageImageView.alpha }

    override init(frame: CGRect) {
        super.init(frame: frame)
        pageImageView.contentMode = .scaleToFill
        pageImageView.isUserInteractionEnabled = false
        clipsToBounds = true
        addSubview(pageImageView)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setPageFrames(_ frames: [UIImage], window: UIWindow) {
        pageFrames = frames
        sourceWindow = window
        setNeedsLayout()
        if !isTransitioning { setTransitionVisibility(isVisible) }
    }

    // 复用打开时的清晰页图，避免回收阶段重新采样导致图像或分数坐标跳变。
    func sourceImage(in windowFrame: CGRect) -> UIImage? {
        guard let sourceWindow, let original = pageFrames.first, original.cgImage != nil,
              WorkMenuTransitionSurfaces.isUsable(windowFrame),
              sourceWindow.bounds.intersects(windowFrame) else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = original.scale
        format.preferredRange = .standard
        return UIGraphicsImageRenderer(size: windowFrame.size, format: format).image { _ in
            original.draw(at: CGPoint(x: sourceWindow.bounds.minX - windowFrame.minX,
                                      y: sourceWindow.bounds.minY - windowFrame.minY))
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if let sourceWindow { pageImageView.frame = convert(sourceWindow.bounds, from: sourceWindow) }
    }

    func configure(reduceTransparency: Bool, style: NeiroMenuPresentationStyle = .work) {
        self.style = style
        self.reduceTransparency = reduceTransparency
        if !isTransitioning { setTransitionVisibility(isVisible) }
    }

    func prepareTransition(isVisible: Bool) {
        isTransitioning = true
        setTransitionVisibility(isVisible)
    }

    func setTransitionVisibility(_ visible: Bool) {
        isVisible = visible
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pageImageView.image = visible ? pageFrames.last : pageFrames.first
        CATransaction.commit()
        pageImageView.alpha = style == .work && !reduceTransparency && !pageFrames.isEmpty
            && (visible || isTransitioning) ? 1 : 0
        let dimming: CGFloat = style == .text ? Self.textDimmingAlpha : (reduceTransparency && style == .work ? 0.2 : 0)
        backgroundColor = visible ? UIColor.black.withAlphaComponent(dimming) : .clear
    }

    func animateTransition(isVisible: Bool, duration: TimeInterval) {
        setTransitionVisibility(isVisible)
        guard style == .work, !reduceTransparency, pageFrames.count > 1 else { return }
        let ordered = isVisible ? pageFrames : Array(pageFrames.reversed())
        let images = ordered.map { image -> CGImage in
            guard let cgImage = image.cgImage else { preconditionFailure("Page blur frames must contain CGImages") }
            return cgImage
        }
        let animation = CAKeyframeAnimation(keyPath: "contents")
        animation.values = images
        animation.keyTimes = images.indices.map { NSNumber(value: Double($0) / Double(images.count - 1)) }
        animation.duration = duration
        animation.calculationMode = .linear
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        pageImageView.layer.add(animation, forKey: Self.blurAnimationKey)
    }

    func finishTransition(isVisible: Bool) {
        pageImageView.layer.removeAnimation(forKey: Self.blurAnimationKey)
        isTransitioning = false
        setTransitionVisibility(isVisible)
    }

    func revealLivePage() {
        pageImageView.alpha = 0
    }
}

/// 自定义呈现保留下层页面，退出后回到原来的内容和滚动位置。
final class WorkMenuPresentationController: UIPresentationController {
    override var shouldRemovePresentersView: Bool { false }
    override var frameOfPresentedViewInContainerView: CGRect { containerView?.bounds ?? .zero }

    override func containerViewWillLayoutSubviews() {
        super.containerViewWillLayoutSubviews()
        presentedView?.frame = frameOfPresentedViewInContainerView
    }
}

struct WorkMenuTransitionSurfaces {
    let preview: UIView
    let menu: UIView
    let backdrop: WorkMenuBackdropView

    static func isUsable(_ frame: CGRect) -> Bool {
        frame.origin.x.isFinite && frame.origin.y.isFinite
            && frame.size.width.isFinite && frame.size.height.isFinite
            && frame.size.width > 0 && frame.size.height > 0
    }

    /// 来源与预览可以重新排版，缩放只能等比，避免文字和封面在展开时变形。
    static func sourceTransform(from source: CGRect, to target: CGRect) -> CGAffineTransform {
        guard isUsable(source), isUsable(target) else { return .identity }
        let scale = min(source.width / target.width, source.height / target.height)
        return CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
                                 tx: source.midX - target.midX, ty: source.midY - target.midY)
    }

    // 以共同封面为锚点，避免标题、标签和面板边距差异造成回收错位。
    static func artworkTransform(viewFrame: CGRect, from artwork: CGRect, to destination: CGRect) -> CGAffineTransform {
        guard isUsable(viewFrame), isUsable(artwork), isUsable(destination) else { return .identity }
        let scale = destination.width / artwork.width
        return CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
            tx: destination.midX - viewFrame.midX - (artwork.midX - viewFrame.midX) * scale,
            ty: destination.midY - viewFrame.midY - (artwork.midY - viewFrame.midY) * scale)
    }

    /// 菜单围绕自身右上角展开，位置不继承卡片的来源轨迹。
    static func menuTransform(for frame: CGRect) -> CGAffineTransform {
        let widthScale: CGFloat = 0.86
        let heightScale: CGFloat = 0.2
        return CGAffineTransform(a: widthScale, b: 0, c: 0, d: heightScale,
                                 tx: (1 - widthScale) * frame.width / 2,
                                 ty: (heightScale - 1) * frame.height / 2)
    }
}

/// 文字菜单提供表面与来源，由统一转场处理呈现和退出。
@MainActor
protocol WorkMenuTransitionProviding: AnyObject {
    var transitionSurfaces: WorkMenuTransitionSurfaces? { get }
    var transitionSourceView: UIView? { get }
    var transitionSourceImage: UIImage? { get }
    var transitionArtworkViews: (source: UIView, preview: UIView)? { get }
    func setTransitionInProgress(_ inProgress: Bool)
}

extension WorkMenuTransitionProviding {
    var transitionSourceView: UIView? { nil }
    var transitionSourceImage: UIImage? { nil }
    var transitionArtworkViews: (source: UIView, preview: UIView)? { nil }
}

/// 一次 UIKit 转场同时驱动背景、预览和菜单；业务收尾仍由原生呈现完成回调负责。
@MainActor
final class WorkMenuAnimator: NSObject, UIViewControllerAnimatedTransitioning {
    let presenting: Bool
    let reduceMotion: Bool
    private var animator: UIViewPropertyAnimator?
    private static let sourceHandoffDuration = 0.35

    init(presenting: Bool, reduceMotion: Bool) {
        self.presenting = presenting
        self.reduceMotion = reduceMotion
    }

    func transitionDuration(using context: (any UIViewControllerContextTransitioning)?) -> TimeInterval {
        reduceMotion ? 0.18 : 0.28
    }

    func animateTransition(using context: any UIViewControllerContextTransitioning) {
        interruptibleAnimator(using: context).startAnimation()
    }

    func interruptibleAnimator(using context: any UIViewControllerContextTransitioning) -> any UIViewImplicitlyAnimating {
        if let animator { return animator }
        let duration = transitionDuration(using: context)
        let animator = UIViewPropertyAnimator(duration: duration, curve: .easeInOut)
        self.animator = animator
        let controllerKey: UITransitionContextViewControllerKey = presenting ? .to : .from
        let viewKey: UITransitionContextViewKey = presenting ? .to : .from
        guard let controller = context.viewController(forKey: controllerKey),
              let provider = controller as? any WorkMenuTransitionProviding,
              let movingView = context.view(forKey: viewKey) else {
            animator.addCompletion { _ in context.completeTransition(false) }
            return animator
        }
        if presenting {
            movingView.frame = context.finalFrame(for: controller)
            context.containerView.addSubview(movingView)
        }
        movingView.setNeedsLayout()
        movingView.layoutIfNeeded()
        guard let surfaces = provider.transitionSurfaces else {
            assertionFailure("Work menu surfaces must be laid out before starting its transition")
            animator.addCompletion { _ in context.completeTransition(false) }
            return animator
        }

        // 静止布局只在这里读取一次，后续 UIKit/SwiftUI 布局不得重写变换中的 frame。
        provider.setTransitionInProgress(true)
        let menuFrame = surfaces.menu.frame
        let previewFrame = surfaces.preview.frame
        let previewRest = CGAffineTransform.identity
        let sourceFrame = self.sourceFrame(provider: provider, preview: surfaces.preview)
        let artworkFrames = self.artworkFrames(provider: provider, preview: surfaces.preview)
        let previewEntrance = reduceMotion ? previewRest
            : artworkFrames.map {
                WorkMenuTransitionSurfaces.artworkTransform(viewFrame: previewFrame, from: $0.preview, to: $0.source)
            } ?? sourceFrame.map { WorkMenuTransitionSurfaces.sourceTransform(from: $0, to: previewFrame) } ?? .identity
        let menuEntrance = reduceMotion ? CGAffineTransform.identity
            : WorkMenuTransitionSurfaces.menuTransform(for: menuFrame)
        let sourceExpanded = sourceFrame.map { frame in
            artworkFrames.map {
                WorkMenuTransitionSurfaces.artworkTransform(viewFrame: frame, from: $0.source, to: $0.preview)
            } ?? WorkMenuTransitionSurfaces.sourceTransform(from: previewFrame, to: frame)
        } ?? .identity
        let sourceReturn: UIImageView?
        if !reduceMotion, let sourceFrame, let image = provider.transitionSourceImage,
           let parent = surfaces.preview.superview {
            let view = UIImageView(image: image)
            view.contentMode = .scaleToFill
            view.frame = sourceFrame
            view.alpha = presenting ? 1 : 0
            view.isUserInteractionEnabled = false
            view.accessibilityElementsHidden = true
            view.accessibilityIdentifier = "work-menu-source-return"
            view.transform = presenting ? .identity : sourceExpanded
            parent.insertSubview(view, belowSubview: surfaces.preview)
            sourceReturn = view
        } else {
            sourceReturn = nil
        }
        if presenting {
            surfaces.preview.transform = previewEntrance
            surfaces.menu.transform = menuEntrance
            surfaces.preview.alpha = reduceMotion || sourceReturn != nil ? 0 : 1
            surfaces.menu.alpha = 0
        }
        surfaces.backdrop.prepareTransition(isVisible: !presenting)
        // 背景容器保持 alpha=1，内部图片及两块交互表面各自过渡。
        // 预览保持在菜单上方，短暂的交叠不会让操作文字压到作品上。
        if surfaces.preview.superview === surfaces.menu.superview {
            surfaces.preview.superview?.bringSubviewToFront(surfaces.preview)
        }
        animator.addAnimations { [presenting, reduceMotion] in
            surfaces.backdrop.animateTransition(isVisible: presenting, duration: duration)
            UIView.animateKeyframes(withDuration: duration, delay: 0, options: [.calculationModeLinear]) {
                if reduceMotion {
                    UIView.addKeyframe(withRelativeStartTime: 0, relativeDuration: 1) {
                        surfaces.preview.alpha = presenting ? 1 : 0
                        surfaces.menu.alpha = presenting ? 1 : 0
                        if !presenting { surfaces.backdrop.revealLivePage() }
                    }
                } else if presenting {
                    UIView.addKeyframe(withRelativeStartTime: 0, relativeDuration: 1) {
                        surfaces.preview.transform = previewRest
                        sourceReturn?.transform = sourceExpanded
                    }
                    UIView.addKeyframe(withRelativeStartTime: 0, relativeDuration: Self.sourceHandoffDuration) {
                        sourceReturn?.alpha = 0
                        surfaces.preview.alpha = 1
                    }
                    UIView.addKeyframe(withRelativeStartTime: 0.22, relativeDuration: 0.78) {
                        surfaces.menu.transform = .identity
                        surfaces.menu.alpha = 1
                    }
                } else {
                    UIView.addKeyframe(withRelativeStartTime: 0, relativeDuration: 0.42) {
                        surfaces.menu.transform = menuEntrance
                        surfaces.menu.alpha = 0
                    }
                    UIView.addKeyframe(withRelativeStartTime: 0, relativeDuration: 1) {
                        surfaces.preview.transform = previewEntrance
                        sourceReturn?.transform = .identity
                    }
                    UIView.addKeyframe(withRelativeStartTime: 1 - Self.sourceHandoffDuration,
                                       relativeDuration: Self.sourceHandoffDuration) {
                        surfaces.preview.alpha = 0
                        sourceReturn?.alpha = 1
                    }
                }
            }
        }
        animator.addCompletion { [presenting] _ in
            let completed = !context.transitionWasCancelled
            let visible = presenting == completed
            surfaces.preview.alpha = visible ? 1 : 0
            surfaces.menu.alpha = visible ? 1 : 0
            surfaces.preview.transform = .identity
            surfaces.menu.transform = .identity
            sourceReturn?.removeFromSuperview()
            surfaces.backdrop.finishTransition(isVisible: visible)
            provider.setTransitionInProgress(false)
            context.completeTransition(completed)
        }
        return animator
    }

    func animationEnded(_ transitionCompleted: Bool) {
        animator = nil
    }

    private func sourceFrame(provider: any WorkMenuTransitionProviding, preview: UIView) -> CGRect? {
        guard !preview.isHidden, let source = provider.transitionSourceView,
              let parent = preview.superview,
              source.window === parent.window, source.window != nil else { return nil }
        let sourceFrame = source.convert(source.bounds, to: parent)
        return WorkMenuTransitionSurfaces.isUsable(sourceFrame) ? sourceFrame : nil
    }

    private func artworkFrames(provider: any WorkMenuTransitionProviding, preview: UIView)
        -> (source: CGRect, preview: CGRect)? {
        guard let views = provider.transitionArtworkViews, let parent = preview.superview,
              views.source.window === parent.window, views.preview.window === parent.window,
              parent.window != nil else { return nil }
        let source = views.source.convert(views.source.bounds, to: parent)
        let target = views.preview.convert(views.preview.bounds, to: parent)
        guard WorkMenuTransitionSurfaces.isUsable(source), WorkMenuTransitionSurfaces.isUsable(target) else { return nil }
        return (source, target)
    }

}
