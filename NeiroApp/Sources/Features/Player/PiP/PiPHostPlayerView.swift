import AVFoundation
import QuartzCore
import SwiftUI
import UIKit

/// 承载 `AVSampleBufferDisplayLayer` 的等比例隐身宿主视图。
/// 通过 `layerClass` 让显示层天然拥有所属 `UIView` 代理，避免系统将整张 `UIWindow` 当作 PiP 缩放对象。
final class PiPHostPlayerView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }

    var onDidMoveToWindow: ((PiPHostPlayerView) -> Void)?
    var onSafeAreaChange: ((PiPHostPlayerView) -> Void)?

    var displayLayer: AVSampleBufferDisplayLayer {
        // SAFETY: layerClass 固定返回 AVSampleBufferDisplayLayer.self。
        layer as! AVSampleBufferDisplayLayer
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        configureView()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureView()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else { return }
        onDidMoveToWindow?(self)
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        guard window != nil else { return }
        onSafeAreaChange?(self)
    }

    private func configureView() {
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        accessibilityElementsHidden = true
        backgroundColor = .clear
        alpha = 1
        clipsToBounds = true
        layer.cornerRadius = LyricsPiPManager.hostCornerRadius
        layer.cornerCurve = .continuous
        displayLayer.opacity = 1
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = UIColor.black.cgColor
    }
}

/// 将等比例采样宿主常驻挂载在根容器内，保持预热且不随页面折叠、切页而被卸载。
struct LyricsPiPHostOverlay: UIViewRepresentable {
    let manager: LyricsPiPManager

    func makeUIView(context: Context) -> PiPHostPlayerView {
        let view = PiPHostPlayerView(frame: CGRect(origin: .zero, size: LyricsPiPManager.hostPointSize))
        manager.bindHostPlayerView(view)
        return view
    }

    func updateUIView(_ uiView: PiPHostPlayerView, context: Context) {
        manager.bindHostPlayerView(uiView)
    }
}
