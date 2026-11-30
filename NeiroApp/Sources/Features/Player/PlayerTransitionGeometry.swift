import SwiftUI
import UIKit

/// 统一计算根页面与模态的播放器转场几何；返回来源失效时保留画布并渐隐。
@MainActor
struct PlayerTransitionGeometry {
    enum Source {
        case root
        case opening(CGRect?)
        case returning(CGRect?)
    }

    enum Mode: Equatable {
        case anchored
        case fadeOnly
    }

    let cardFrame: CGRect
    let miniFrame: CGRect
    let fullSize: CGSize
    let mode: Mode
    /// 向下锚点使用卡片顶部行程；无向下行程时按完整画布高度映射手势进度。
    let verticalTravelDistance: CGFloat
    private static let horizontalInset: CGFloat = 10

    /// 画布须容纳播放条与边距；无效画布或进场来源返回 nil。
    init?(canvasSize: CGSize, canvasWindowFrame: CGRect?, source: Source, progress: CGFloat) {
        // 先检查原始尺寸；CGRect.width/height 会标准化负尺寸，不能据此判断画布是否可用。
        guard canvasSize.width.isFinite, canvasSize.height.isFinite,
              canvasSize.width > Self.horizontalInset * 2,
              canvasSize.height >= MiniPlayer.occupiedHeight else { return nil }
        let full = CGRect(x: Self.horizontalInset, y: 0, width: canvasSize.width - Self.horizontalInset * 2,
                          height: canvasSize.height - MiniPlayer.bottomSpacing)
        guard Self.isValid(full), progress.isFinite else { return nil }
        let origin: CGRect
        switch source {
        case .root:
            origin = CGRect(x: full.minX, y: full.maxY - MiniPlayer.visualHeight,
                            width: full.width, height: MiniPlayer.visualHeight)
            mode = .anchored
        case .opening(let frame):
            guard let measured = Self.measuredOrigin(frame, in: canvasWindowFrame) else { return nil }
            origin = measured
            mode = .anchored
        case .returning(let frame):
            if let measured = Self.measuredOrigin(frame, in: canvasWindowFrame) {
                origin = measured
                mode = .anchored
            } else {
                // 返回位置不可用时整卡淡出，既不猜测落点，也不移除播放器内的子页面。
                origin = full
                mode = .fadeOnly
            }
        }
        let downwardTravel = origin.minY - full.minY
        verticalTravelDistance = mode == .anchored && downwardTravel > 0 ? downwardTravel : full.height
        let p = min(1, max(0, progress))
        miniFrame = origin
        // 整体平移：卡片保持全屏尺寸不压缩，仅做纵向位移，消除内容与背景的相对错位。
        let offsetY = (1 - p) * verticalTravelDistance
        cardFrame = CGRect(
            x: PlayerCardTransitionHost.lerp(origin.minX, full.minX, p),
            y: full.minY + offsetY,
            width: full.width,
            height: full.height)
        fullSize = full.size
    }

    private static func measuredOrigin(_ frame: CGRect?, in canvas: CGRect?) -> CGRect? {
        guard let frame, let canvas, isValid(frame), isValid(canvas), frame.intersects(canvas) else { return nil }
        return frame.offsetBy(dx: -canvas.minX, dy: -canvas.minY)
    }

    static func isValid(_ frame: CGRect) -> Bool {
        frame.minX.isFinite && frame.minY.isFinite && frame.maxX.isFinite && frame.maxY.isFinite
            && frame.size.width.isFinite && frame.size.height.isFinite
            && frame.size.width > 0 && frame.size.height > 0
    }
}

/// 读取播放条在当前窗口中的坐标锚点。
@MainActor
final class PlayerTransitionSourceAnchor {
    weak var view: UIView?

    var windowFrame: CGRect? {
        guard let view, let window = view.window else { return nil }
        let frame = view.convert(view.bounds, to: window)
        return PlayerTransitionGeometry.isValid(frame) ? frame : nil
    }
}

/// 上报播放条的实测窗口矩形，并保留可在点击时读取的视图锚点。
/// 布局回调在主队列交付。
struct PlayerTransitionSourceReader: UIViewRepresentable {
    let anchor: PlayerTransitionSourceAnchor
    let onReady: (CGRect) -> Void

    func makeUIView(context: Context) -> SourceView {
        let view = SourceView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        anchor.view = view
        view.onReady = onReady
        return view
    }

    func updateUIView(_ view: SourceView, context: Context) {
        anchor.view = view
        view.onReady = onReady
    }

    final class SourceView: UIView {
        var onReady: ((CGRect) -> Void)?

        override func layoutSubviews() {
            super.layoutSubviews()
            reportFrame()
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            reportFrame()
        }

        private func reportFrame() {
            guard let window else { return }
            guard PlayerTransitionGeometry.isValid(convert(bounds, to: window)) else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, let window = self.window else { return }
                let frame = self.convert(self.bounds, to: window)
                guard PlayerTransitionGeometry.isValid(frame) else { return }
                self.onReady?(frame)
            }
        }
    }
}

/// 系统覆盖层完成显示并取得有效画布后，再交给共享播放器执行展开动画。
struct PlayerTransitionCanvasObserver: UIViewControllerRepresentable {
    let onFrame: (CGRect) -> Void
    let onReady: () -> Void

    func makeUIViewController(context: Context) -> CanvasController {
        let controller = CanvasController()
        controller.onFrame = onFrame
        controller.onReady = onReady
        return controller
    }

    func updateUIViewController(_ controller: CanvasController, context: Context) {
        controller.onFrame = onFrame
        controller.onReady = onReady
    }

    /// 区分真实出现与布局更新，防止过期回调重复启动转场。
    final class CanvasController: UIViewController {
        var onFrame: ((CGRect) -> Void)?
        var onReady: (() -> Void)?
        private var hasAppeared = false
        private var readinessDelivered = false
        private var lastFrame: CGRect?
        private var appearanceGeneration: UInt64 = 0

        override func loadView() {
            view = UIView()
            view.backgroundColor = .clear
            view.isUserInteractionEnabled = false
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            reportLayout()
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            appearanceGeneration &+= 1
            hasAppeared = true
            readinessDelivered = false
            reportLayout()
        }

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            appearanceGeneration &+= 1
            hasAppeared = false
            readinessDelivered = false
        }

        private func reportLayout() {
            guard let window = view.window else { return }
            let frame = view.convert(view.bounds, to: window)
            guard PlayerTransitionGeometry.isValid(frame) else { return }
            let generation = appearanceGeneration
            DispatchQueue.main.async { [weak self] in
                guard let self, self.appearanceGeneration == generation,
                      let window = self.view.window else { return }
                let currentFrame = self.view.convert(self.view.bounds, to: window)
                guard PlayerTransitionGeometry.isValid(currentFrame) else { return }
                if self.lastFrame != currentFrame {
                    self.lastFrame = currentFrame
                    self.onFrame?(currentFrame)
                }
                guard self.hasAppeared, !self.readinessDelivered else { return }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.hasAppeared, !self.readinessDelivered,
                          self.appearanceGeneration == generation,
                          let window = self.view.window,
                          PlayerTransitionGeometry.isValid(self.view.convert(self.view.bounds, to: window)) else { return }
                    self.readinessDelivered = true
                    self.onReady?()
                }
            }
        }
    }
}
