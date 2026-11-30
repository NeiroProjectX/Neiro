import SwiftUI
import UIKit

// MARK: - 键盘 frame 解析

/// 读取键盘末帧与动画参数，由宿主转换为局部坐标，适配多窗口原点。
struct KeyboardInfo {
    /// 键盘最终 endFrame（屏幕坐标，通知原始值）。
    let endFrame: CGRect
    let duration: Double
    let animation: Animation
    let isHidden: Bool

    init?(_ note: Notification) {
        guard let info = note.userInfo,
              let endFrame = info[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect,
              let duration = info[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double else { return nil }
        self.endFrame = endFrame
        self.duration = duration
        self.isHidden = note.name == UIResponder.keyboardWillHideNotification || endFrame.isEmpty
        self.animation = KeyboardInfo.animation(duration: duration, note: note)
    }

    /// 将系统键盘动画曲线映射为 SwiftUI 动画，特殊曲线使用贝塞尔近似。
    static func animation(duration: Double, note: Notification) -> Animation {
        let d = max(0.18, duration)
        let curve = (note.userInfo?[UIResponder.keyboardAnimationCurveUserInfoKey] as? Int) ?? 7
        switch curve {
        case 0: return .easeInOut(duration: d)
        case 1: return .easeIn(duration: d)
        case 2: return .easeOut(duration: d)
        case 3: return .linear(duration: d)
        default:
            return .timingCurve(0.25, 0.1, 0.25, 1.0, duration: d)
        }
    }
}

/// 通知坐标先经过所属窗口转换，再判断是否遮挡当前宿主；浮动键盘与侧方窗口同样按交集处理。
@MainActor
enum PanelKeyboardGeometry {
    static func localMinY(screenFrame: CGRect?, in host: UIView) -> CGFloat? {
        guard let screenFrame, let window = host.window,
              !screenFrame.isNull, !screenFrame.isInfinite else { return nil }
        let inWindow = window.convert(screenFrame, from: window.screen.coordinateSpace)
        let local = host.convert(inWindow, from: window)
        let intersection = host.bounds.intersection(local)
        guard !intersection.isNull, intersection.width > 0, intersection.height > 0 else { return nil }
        return max(0, intersection.minY - host.bounds.minY)
    }
}

/// 转换所属窗口的键盘通知，只上报宿主局部遮挡位置。
struct PanelKeyboardObserver: UIViewRepresentable {
    let onChange: (CGFloat?, Animation) -> Void

    func makeUIView(context: Context) -> ObserverView {
        let view = ObserverView()
        view.onChange = onChange
        return view
    }

    func updateUIView(_ view: ObserverView, context: Context) {
        view.onChange = onChange
        view.report(animation: .easeInOut(duration: 0.22))
    }

    final class ObserverView: UIView {
        var onChange: ((CGFloat?, Animation) -> Void)?
        private let notificationCenter: NotificationCenter
        private var keyboardScreenFrame: CGRect?
        private var reportedMinY: CGFloat?

        init(notificationCenter: NotificationCenter = .default) {
            self.notificationCenter = notificationCenter
            super.init(frame: .zero)
            isUserInteractionEnabled = false
            accessibilityElementsHidden = true
            notificationCenter.addObserver(self, selector: #selector(frameChanged(_:)),
                               name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
            notificationCenter.addObserver(self, selector: #selector(keyboardHidden(_:)),
                               name: UIResponder.keyboardWillHideNotification, object: nil)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        deinit { notificationCenter.removeObserver(self) }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            report(animation: .easeInOut(duration: 0.22))
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            report(animation: .easeInOut(duration: 0.22))
        }

        @objc private func frameChanged(_ note: Notification) {
            guard let info = KeyboardInfo(note) else { return }
            keyboardScreenFrame = info.isHidden ? nil : info.endFrame
            report(animation: info.animation)
        }

        @objc private func keyboardHidden(_ note: Notification) {
            keyboardScreenFrame = nil
            report(animation: KeyboardInfo(note)?.animation ?? .easeInOut(duration: 0.22))
        }

        func report(animation: Animation) {
            let minY = PanelKeyboardGeometry.localMinY(screenFrame: keyboardScreenFrame, in: self)
            guard minY != reportedMinY else { return }
            reportedMinY = minY
            DispatchQueue.main.async { [weak self] in
                guard let self, self.reportedMinY == minY else { return }
                self.onChange?(minY, animation)
            }
        }
    }
}

// MARK: - 可见区与卡片定位

/// 根据宿主局部键盘坐标计算卡片中心和扣除安全区后的可见高度。
/// 仅提供位移与可见空间，内容适配由面板承载器完成。
struct PanelPlacement {
    /// 卡片中心相对 Host geo 中心的 offset（用于 `.offset(y:)`）。
    let offset: CGFloat
    /// 可见区高度（键盘上方可用区），注入 panelVisibleHeight 供消费者收缩中间区。
    let visibleHeight: CGFloat

    static func compute(
        keyboardMinYLocal: CGFloat?,
        hostHeight: CGFloat,
        safeAreaTop: CGFloat,
        safeAreaBottom: CGFloat
    ) -> PanelPlacement {
        let visibleTop = safeAreaTop + 12
        let deviceBottomLimit = hostHeight - safeAreaBottom
        let visibleBottomLimit: CGFloat
        if let kbMinY = keyboardMinYLocal, kbMinY >= 0, kbMinY < deviceBottomLimit {
            visibleBottomLimit = kbMinY
        } else {
            visibleBottomLimit = deviceBottomLimit
        }
        let visibleBottom = visibleBottomLimit - 12
        let visibleHeight = max(0, visibleBottom - visibleTop)
        let targetMidY = visibleTop + visibleHeight / 2
        return PanelPlacement(offset: targetMidY - hostHeight / 2, visibleHeight: visibleHeight)
    }
}

// MARK: - 面板宽度

/// 按宿主可用宽度约束面板，避免窄屏或分屏越界。
enum PanelSizing {
    static func compactWidth(h: UserInterfaceSizeClass?, v: UserInterfaceSizeClass?, available: CGFloat) -> CGFloat {
        let target: CGFloat = (v == .compact || (h == .regular && v == .regular)) ? 420 : 330
        return min(target, max(0, available - 32))
    }
    static func searchWidth(h: UserInterfaceSizeClass?, v: UserInterfaceSizeClass?, available: CGFloat) -> CGFloat {
        let target: CGFloat = (v == .compact || (h == .regular && v == .regular)) ? 520 : 340
        return min(target, max(0, available - 32))
    }
}

// MARK: - 面板可见高度环境值

/// 宿主扣除安全区和键盘后的可见高度；未注入时为无界。
private struct PanelVisibleHeightKey: EnvironmentKey {
    static let defaultValue: CGFloat = .infinity
}

// MARK: - 面板可用宽度环境值

/// 宿主可用宽度；未注入时不额外限制各面板的目标宽度。
private struct PanelAvailableWidthKey: EnvironmentKey {
    static let defaultValue: CGFloat = .infinity
}

extension EnvironmentValues {
    var panelAvailableWidth: CGFloat {
        get { self[PanelAvailableWidthKey.self] }
        set { self[PanelAvailableWidthKey.self] = newValue }
    }

    var panelVisibleHeight: CGFloat {
        get { self[PanelVisibleHeightKey.self] }
        set { self[PanelVisibleHeightKey.self] = newValue }
    }
}
