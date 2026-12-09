import SwiftUI
import UIKit
import CoreImage

/// 为应用窗口安装随场景激活状态切换的隐私覆盖层。
struct AppPrivacyModifier: ViewModifier {
    @AppStorage("blurContentInAppSwitcher") private var isEnabled = true

    func body(content: Content) -> some View {
        content.background {
            AppPrivacyWindowReader(isEnabled: isEnabled)
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

/// 转交隐私设置，并在 SwiftUI 桥接视图拆卸时解除窗口绑定。
struct AppPrivacyWindowReader: UIViewRepresentable {
    let isEnabled: Bool
    var controller: AppPrivacyWindowController? = nil

    func makeUIView(context: Context) -> AppPrivacyWindowView {
        AppPrivacyWindowView(controller: controller ?? AppPrivacyWindowController())
    }

    func updateUIView(_ view: AppPrivacyWindowView, context: Context) {
        view.controller.setEnabled(isEnabled)
    }

    static func dismantleUIView(_ view: AppPrivacyWindowView, coordinator: ()) { view.stop() }
}

/// 跟踪来源视图的窗口归属，区分全屏遮盖与真正移除。
@MainActor
final class AppPrivacyWindowView: UIView {
    let controller: AppPrivacyWindowController
    private var isActive = true

    init(controller: AppPrivacyWindowController) {
        self.controller = controller
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        // 全屏呈现可临时移出根页面；只有桥接视图真正拆卸时才解除窗口保护。
        if isActive, let window { controller.bind(to: window) }
    }

    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        if superview == nil { controller.unbind() }
    }

    func stop() {
        isActive = false
        controller.unbind()
    }
}

/// 按所属场景的激活状态维护窗口级隐私覆盖层。
@MainActor
final class AppPrivacyWindowController: NSObject {
    private(set) weak var window: UIWindow?
    private let notificationCenter: NotificationCenter
    private var isEnabled = false
    private var sceneIsInactive = false
    private(set) var overlay: UIVisualEffectView?
    /// 已换成纯高斯模糊窗口快照时指向该图；为 nil 表示当前仍是系统材质兜底形态。
    private(set) var shieldBlurImageView: UIImageView?
    /// 覆盖层顶部的半透明黑色压暗层：纯模糊仍能辨认轮廓，靠它维持最低限度的隐私与可读性。
    private(set) var shieldScrimView: UIView?
    /// 高于系统呈现容器的默认 zPosition，使后来打开的 sheet 仍被隐私层覆盖。
    static let overlayZPosition: CGFloat = 10_000
    /// 压暗层透明度。
    static let scrimAlpha: CGFloat = 0.16
    /// 校验采样图是否为空白快照时复用同一个 CIContext（创建代价高）。
    private static let imageContext = CIContext()

    /// 测试注入点：替换窗口采样。生产路径保持 nil，走 `captureWindowSnapshot(in:excluding:)`。
    /// 返回 nil 表示"采样失败"，用于验证材质兜底路径。
    var snapshotProvider: (@MainActor () -> UIImage?)?

    init(notificationCenter: NotificationCenter = .default) {
        self.notificationCenter = notificationCenter
        super.init()
    }

    func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        refresh()
    }

    func bind(to window: UIWindow) {
        guard self.window !== window else { return }
        unbind()
        self.window = window
        guard let scene = window.windowScene else { return }
        sceneIsInactive = scene.activationState != .foregroundActive
        notificationCenter.addObserver(self, selector: #selector(sceneWillDeactivate(_:)),
                                       name: UIScene.willDeactivateNotification, object: scene)
        notificationCenter.addObserver(self, selector: #selector(sceneDidActivate(_:)),
                                       name: UIScene.didActivateNotification, object: scene)
        refresh()
    }

    func unbind() {
        notificationCenter.removeObserver(self)
        removeOverlay()
        window = nil
        sceneIsInactive = false
    }

    @objc private func sceneWillDeactivate(_ notification: Notification) {
        guard let scene = notification.object as? UIWindowScene, scene === window?.windowScene else { return }
        sceneIsInactive = true
        refresh()
    }

    @objc private func sceneDidActivate(_ notification: Notification) {
        guard let scene = notification.object as? UIWindowScene, scene === window?.windowScene else { return }
        sceneIsInactive = false
        // 只有"回前台"走淡出；关闭开关、解绑、窗口丢失一律瞬时移除（见 removeOverlay）。
        fadeOutOverlay()
    }

    /// 返回前台时的遮罩淡出过渡时长。
    private static let revealFadeDuration: TimeInterval = 0.28

    /// 正在进行的淡出；重新进入非活跃时必须能取消它。
    private var revealAnimator: UIViewPropertyAnimator?

    private func refresh() {
        guard isEnabled, sceneIsInactive, let window else {
            removeOverlay()
            return
        }
        // 取消淡出动画并恢复遮罩不透明度，先置空引用避免完成回调误清理。
        let interrupted = revealAnimator
        revealAnimator = nil
        interrupted?.stopAnimation(true)
        if let overlay {
            overlay.alpha = 1
            overlay.frame = window.bounds
            window.bringSubviewToFront(overlay)
            return
        }
        installShield(in: window)
    }

    // MARK: - 遮罩安装（覆盖优先，模糊其次）

    /// 同步安装隐私遮罩，并在获取窗口快照后应用高斯模糊效果。
    private func installShield(in window: UIWindow) {
        CATransaction.begin()
        defer { CATransaction.commit() }
        let shield = makeMaterialShield(in: window)
        overlay = shield
        applyBlurSnapshot(in: window, to: shield)
    }

    /// 装上系统材质遮罩：它立刻覆盖窗口，同时是采样/模糊失败时的最终兜底形态。
    private func makeMaterialShield(in window: UIWindow) -> UIVisualEffectView {
        let shield = UIVisualEffectView(effect: UIBlurEffect(style: .systemMaterial))
        // 设置纯黑底色，确保快照异常或透明时仍有完整遮挡。
        shield.backgroundColor = .black
        shield.frame = window.bounds
        shield.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        shield.layer.zPosition = Self.overlayZPosition
        shield.isUserInteractionEnabled = false
        shield.isAccessibilityElement = false
        shield.accessibilityElementsHidden = true
        let scrim = UIView(frame: shield.bounds)
        scrim.backgroundColor = UIColor.black.withAlphaComponent(Self.scrimAlpha)
        scrim.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scrim.isUserInteractionEnabled = false
        shield.contentView.addSubview(scrim)
        shieldScrimView = scrim
        window.addSubview(shield)
        window.layoutIfNeeded()
        return shield
    }

    /// 应用高斯模糊窗口快照；快照异常时保持系统材质形态。
    private func applyBlurSnapshot(in window: UIWindow, to shield: UIVisualEffectView) {
        let snapshot: UIImage?
        if let provider = snapshotProvider {
            snapshot = provider()
        } else {
            snapshot = captureWindowSnapshot(in: window, excluding: shield)
        }
        guard let snapshot = snapshot, isUsable(snapshot: snapshot),
              let blurred = try? WorkMenuPageBackdrop.blur(image: snapshot) else { return }
        let imageView = UIImageView(image: blurred)
        imageView.frame = shield.bounds
        imageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        imageView.contentMode = .scaleToFill
        imageView.isUserInteractionEnabled = false
        imageView.isAccessibilityElement = false
        imageView.accessibilityElementsHidden = true
        // 插到压暗层下面：先模糊，再压暗。
        shield.contentView.insertSubview(imageView, at: 0)
        shield.effect = nil
        shieldBlurImageView = imageView
    }

    /// 采样窗口当前内容；采样期间临时隐藏遮罩，避免把遮罩自己画进原图。
    ///
    /// 隐藏与恢复同处一个 `CATransaction`（见 `installShield(in:)`），因此不会产生可见帧。
    /// 只使用 `afterScreenUpdates: false`：它不会请求新的屏幕更新。
    private func captureWindowSnapshot(in window: UIWindow, excluding shield: UIView) -> UIImage? {
        let bounds = window.bounds
        guard !window.isHidden, window.alpha == 1, window.rootViewController != nil,
              bounds.origin.x.isFinite, bounds.origin.y.isFinite,
              bounds.width.isFinite, bounds.height.isFinite,
              bounds.width > 0, bounds.height > 0 else { return nil }
        let wasHidden = shield.isHidden
        shield.isHidden = true
        defer { shield.isHidden = wasHidden }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        format.preferredRange = .standard
        var complete = false
        let snapshot = UIGraphicsImageRenderer(size: bounds.size, format: format).image { renderer in
            renderer.cgContext.translateBy(x: -bounds.minX, y: -bounds.minY)
            complete = window.drawHierarchy(in: bounds, afterScreenUpdates: false)
        }
        guard complete else { return nil }
        return snapshot
    }

    /// 采样图可用性校验：整幅几乎全透明说明这次采样没拿到真实内容（例如窗口尚未渲染），
    /// 此时换成模糊图等于失败开放，必须退回材质兜底。
    private func isUsable(snapshot: UIImage) -> Bool {
        guard let source = snapshot.cgImage, source.width > 0, source.height > 0 else { return false }
        let input = CIImage(cgImage: source)
        let extent = input.extent
        let filter = CIFilter(name: "CIAreaAverage", parameters: [
            kCIInputImageKey: input,
            kCIInputExtentKey: CIVector(x: extent.origin.x, y: extent.origin.y,
                                        z: extent.size.width, w: extent.size.height)
        ])
        guard let output = filter?.outputImage else { return false }
        var bitmap = [UInt8](repeating: 0, count: 4)
        Self.imageContext.render(output, toBitmap: &bitmap, rowBytes: 4,
                                 bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                                 format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
        // 校验平均 alpha 阈值（>= 200），过滤半透明或未完成渲染的无效快照。
        return bitmap[3] >= 200
    }

    /// 立即移除：关闭开关、解绑、窗口丢失等路径用，**不做过渡**。
    /// 回前台的柔和淡出走 `fadeOutOverlay()`。
    private func removeOverlay() {
        // 先清空引用再停止动画，避免完成回调重复执行。
        let interrupted = revealAnimator
        revealAnimator = nil
        interrupted?.stopAnimation(true)
        overlay?.removeFromSuperview()
        overlay = nil
        shieldBlurImageView = nil
        shieldScrimView = nil
    }

    /// 回前台时淡出遮罩而非硬切；系统开启「减弱动态效果」时保持瞬时移除。
    private func fadeOutOverlay() {
        guard let overlay else { return }
        guard !UIAccessibility.isReduceMotionEnabled else {
            removeOverlay()
            return
        }
        // 先清空引用再停止先前的淡出动画。
        let interrupted = revealAnimator
        revealAnimator = nil
        interrupted?.stopAnimation(true)
        let animator = UIViewPropertyAnimator(duration: Self.revealFadeDuration, curve: .easeOut) {
            overlay.alpha = 0
        }
        animator.addCompletion { [weak self, weak animator] _ in
            // 仅在当前动画实例未被接管时清理遮罩。
            guard let self, let animator, self.revealAnimator === animator else { return }
            overlay.removeFromSuperview()
            self.overlay = nil
            self.shieldBlurImageView = nil
            self.shieldScrimView = nil
            self.revealAnimator = nil
        }
        revealAnimator = animator
        animator.startAnimation()
    }
}
