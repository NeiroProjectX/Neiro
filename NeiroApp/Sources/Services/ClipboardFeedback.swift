import UIKit

/// 复制操作共用一次触觉和一个短暂气泡，避免页面、菜单各自维护反馈。
@MainActor
enum ClipboardFeedback {
    private static var bubble: ClipboardFeedbackBubble?
    private static var dismissalTask: Task<Void, Never>?

    /// `message` 的形参是 `String`，气泡与无障碍播报都按原样显示，因此在这里
    /// 统一把中文原文当键查表：调用方（菜单、页面、播放器）只需传键本身。
    /// 对不同语言下已经解析过的文本是幂等的。
    static func showToast(message: String) {
        let resolved = message.neiroLocalized
        UIAccessibility.post(notification: .announcement, argument: resolved)
        show(resolved)
    }

    static func copy(_ text: String, message: String) {
        UIPasteboard.general.string = text
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        let resolved = message.neiroLocalized
        UIAccessibility.post(notification: .announcement, argument: resolved)
        show(resolved)
    }

    /// 将图片写入 UIPasteboard.general.image 并弹出反馈；不写入 string 字段，避免覆盖剪贴板位图。
    static func copyImage(_ image: UIImage, message: String) {
        UIPasteboard.general.image = image
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        let resolved = message.neiroLocalized
        UIAccessibility.post(notification: .announcement, argument: resolved)
        show(resolved)
    }

    private static func show(_ message: String) {
        dismissalTask?.cancel()
        dismissalTask = nil
        let window = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }
            .flatMap(\.windows)
            .first { $0.isKeyWindow }
        if bubble?.window !== window {
            bubble?.removeFromSuperview()
            bubble = nil
        }
        guard let window, var presenter = window.rootViewController else { return }
        // 菜单退出时的复制仍定位到其页面，避免跟随临时 popover 一起消失。
        while let presented = presenter.presentedViewController,
              !presented.isBeingDismissed,
              presented.modalPresentationStyle != .popover,
              !(presented is UIAlertController) {
            presenter = presented
        }

        let currentBubble: ClipboardFeedbackBubble
        if let bubble {
            currentBubble = bubble
        } else {
            currentBubble = ClipboardFeedbackBubble(frame: .zero)
            currentBubble.translatesAutoresizingMaskIntoConstraints = false
            // 直接挂在已有窗口上，使 sheet 和全屏播放器都能显示；不参与触摸命中。
            window.addSubview(currentBubble)
            bubble = currentBubble
        }
        currentBubble.text = message
        currentBubble.position(in: presenter.view,
                               playerClearance: AudioPlayerService.shared.currentTrack == nil
                                   ? 0 : MiniPlayer.occupiedHeight)
        // 窗口子视图不继承 SwiftUI 的外观环境，跟随当前呈现控制器的实际模式。
        currentBubble.overrideUserInterfaceStyle = presenter.traitCollection.userInterfaceStyle
        window.bringSubviewToFront(currentBubble)
        dismissalTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 1_500_000_000)
            } catch is CancellationError {
                return
            } catch {
                NSLog("Clipboard feedback timer failed: %@", String(describing: error))
            }
            // 同文复制也重新计时；被取消的旧任务不能移除后一次操作的气泡。
            guard !Task.isCancelled else { return }
            currentBubble.removeFromSuperview()
            bubble = nil
            dismissalTask = nil
        }
    }
}

final class ClipboardFeedbackBubble: UILabel {
    private let textInsets = UIEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
    private var positionConstraints: [NSLayoutConstraint] = []

    func position(in host: UIView, playerClearance: CGFloat) {
        NSLayoutConstraint.deactivate(positionConstraints)
        let safeArea = host.safeAreaLayoutGuide
        positionConstraints = [
            centerXAnchor.constraint(equalTo: safeArea.centerXAnchor),
            bottomAnchor.constraint(equalTo: safeArea.bottomAnchor, constant: -(playerClearance + 24)),
            widthAnchor.constraint(lessThanOrEqualTo: safeArea.widthAnchor, constant: -32),
            widthAnchor.constraint(lessThanOrEqualToConstant: 320)
        ]
        NSLayoutConstraint.activate(positionConstraints)
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        font = UIFontMetrics(forTextStyle: .caption1)
            .scaledFont(for: .systemFont(ofSize: 13, weight: .medium))
        adjustsFontForContentSizeCategory = true
        textColor = .label
        backgroundColor = .secondarySystemBackground
        textAlignment = .center
        numberOfLines = 2
        layer.cornerRadius = 8
        clipsToBounds = true
        isUserInteractionEnabled = false
        isAccessibilityElement = false
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func drawText(in rect: CGRect) {
        super.drawText(in: rect.inset(by: textInsets))
    }

    override var intrinsicContentSize: CGSize {
        let size = super.intrinsicContentSize
        return CGSize(width: size.width + textInsets.left + textInsets.right,
                      height: size.height + textInsets.top + textInsets.bottom)
    }
}
