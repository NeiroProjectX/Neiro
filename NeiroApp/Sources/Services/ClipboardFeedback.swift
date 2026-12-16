import SwiftUI
import UIKit

/// 复制操作与全局顶部轻量浮条共用窗口级非交互反馈，确保全屏播放器与各类半屏弹窗之上均可见。
@MainActor
enum ClipboardFeedback {
    private static var bubble: ClipboardFeedbackBubble?
    private static var dismissalTask: Task<Void, Never>?
    private static var topNotice: TopNoticeToastView?
    private static var topNoticeTask: Task<Void, Never>?
    private static var topNoticeRevision: UInt64 = 0

    /// 顶部原位轻提示（用于防外放等全局状态提醒），直接挂载到当前活跃窗口之上，不随弹窗被遮挡。
    static func showTopNotice(message: String, systemImage: String? = nil, duration: TimeInterval = 2.5) {
        let resolved = message.neiroLocalized
        UIAccessibility.post(notification: .announcement, argument: resolved)
        presentTopNotice(resolved, systemImage: systemImage, duration: duration)
    }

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
        NeiroHaptics.impact(.light)
        let resolved = message.neiroLocalized
        UIAccessibility.post(notification: .announcement, argument: resolved)
        show(resolved)
    }

    /// 将图片写入 UIPasteboard.general.image 并弹出反馈；不写入 string 字段，避免覆盖剪贴板位图。
    static func copyImage(_ image: UIImage, message: String) {
        UIPasteboard.general.image = image
        NeiroHaptics.impact(.light)
        let resolved = message.neiroLocalized
        UIAccessibility.post(notification: .announcement, argument: resolved)
        show(resolved)
    }

    private static func activeKeyWindowAndPresenter() -> (UIWindow, UIViewController)? {
        let window = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }
            .flatMap(\.windows)
            .first { $0.isKeyWindow }
        guard let window, var presenter = window.rootViewController else { return nil }
        while let presented = presenter.presentedViewController,
              !presented.isBeingDismissed,
              presented.modalPresentationStyle != .popover,
              !(presented is UIAlertController) {
            presenter = presented
        }
        return (window, presenter)
    }

    private static func presentTopNotice(_ message: String, systemImage: String?, duration: TimeInterval) {
        topNoticeTask?.cancel()
        topNoticeTask = nil
        topNoticeRevision &+= 1
        let shownRevision = topNoticeRevision

        guard let (window, presenter) = activeKeyWindowAndPresenter() else { return }

        if topNotice?.window !== window {
            topNotice?.removeFromSuperview()
            topNotice = nil
        }

        let notice: TopNoticeToastView
        let isNew: Bool
        if let existing = topNotice {
            notice = existing
            isNew = false
        } else {
            notice = TopNoticeToastView(frame: .zero)
            notice.translatesAutoresizingMaskIntoConstraints = false
            window.addSubview(notice)
            NSLayoutConstraint.activate([
                notice.centerXAnchor.constraint(equalTo: window.safeAreaLayoutGuide.centerXAnchor),
                notice.topAnchor.constraint(equalTo: window.safeAreaLayoutGuide.topAnchor, constant: 10),
                notice.widthAnchor.constraint(lessThanOrEqualTo: window.safeAreaLayoutGuide.widthAnchor, constant: -32)
            ])
            topNotice = notice
            isNew = true
        }

        let style = presenter.traitCollection.userInterfaceStyle
        notice.overrideUserInterfaceStyle = style
        notice.configure(message: message, systemImage: systemImage, traits: presenter.traitCollection)
        window.bringSubviewToFront(notice)
        window.layoutIfNeeded()

        if isNew {
            let reduceMotion = UIAccessibility.isReduceMotionEnabled
            notice.alpha = 0
            notice.transform = reduceMotion ? .identity : CGAffineTransform(scaleX: 0.94, y: 0.94)
            UIView.animate(
                withDuration: reduceMotion ? 0.15 : 0.22,
                delay: 0,
                usingSpringWithDamping: 0.88,
                initialSpringVelocity: 0.15,
                options: [.allowUserInteraction, .beginFromCurrentState]
            ) {
                notice.alpha = 1
                notice.transform = .identity
            }
        } else {
            notice.alpha = 1
            notice.transform = .identity
        }

        let clampedDuration = max(0.8, duration)
        topNoticeTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .seconds(clampedDuration))
            } catch is CancellationError {
                return
            } catch {
                return
            }
            guard !Task.isCancelled, topNotice === notice else { return }
            let reduceMotion = UIAccessibility.isReduceMotionEnabled
            UIView.animate(
                withDuration: 0.18,
                delay: 0,
                options: [.curveEaseOut, .beginFromCurrentState]
            ) {
                notice.alpha = 0
                if !reduceMotion {
                    notice.transform = CGAffineTransform(scaleX: 0.96, y: 0.96)
                }
            } completion: { _ in
                if topNoticeRevision == shownRevision, topNotice === notice {
                    notice.removeFromSuperview()
                    topNotice = nil
                    topNoticeTask = nil
                }
            }
        }
    }

    private static func show(_ message: String) {
        dismissalTask?.cancel()
        dismissalTask = nil
        guard let (resolvedWindow, presenter) = activeKeyWindowAndPresenter() else { return }
        if bubble?.window !== resolvedWindow {
            bubble?.removeFromSuperview()
            bubble = nil
        }

        let currentBubble: ClipboardFeedbackBubble
        if let bubble {
            currentBubble = bubble
        } else {
            currentBubble = ClipboardFeedbackBubble(frame: .zero)
            currentBubble.translatesAutoresizingMaskIntoConstraints = false
            // 直接挂在已有窗口上，使 sheet 和全屏播放器都能显示；不参与触摸命中。
            resolvedWindow.addSubview(currentBubble)
            bubble = currentBubble
        }
        currentBubble.text = message
        currentBubble.position(in: presenter.view,
                               playerClearance: AudioPlayerService.shared.currentTrack == nil
                                   ? 0 : MiniPlayer.occupiedHeight)
        // 窗口子视图不继承 SwiftUI 的外观环境，跟随当前呈现控制器的实际模式。
        currentBubble.overrideUserInterfaceStyle = presenter.traitCollection.userInterfaceStyle
        resolvedWindow.bringSubviewToFront(currentBubble)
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

private final class TopNoticeToastView: UIView {
    private let stackView = UIStackView()
    private let iconView = UIImageView()
    private let label = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false

        layer.cornerRadius = 8
        layer.cornerCurve = .continuous
        layer.borderWidth = 0.8
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.28
        layer.shadowRadius = 10
        layer.shadowOffset = CGSize(width: 0, height: 4)

        stackView.axis = .horizontal
        stackView.alignment = .center
        stackView.spacing = 8
        stackView.translatesAutoresizingMaskIntoConstraints = false

        iconView.contentMode = .scaleAspectFit
        iconView.setContentHuggingPriority(.required, for: .horizontal)
        iconView.setContentCompressionResistancePriority(.required, for: .horizontal)

        label.font = .systemFont(ofSize: 13, weight: .semibold)
        label.numberOfLines = 2
        label.lineBreakMode = .byTruncatingTail

        stackView.addArrangedSubview(iconView)
        stackView.addArrangedSubview(label)
        addSubview(stackView)

        NSLayoutConstraint.activate([
            stackView.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            stackView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            stackView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            stackView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @MainActor
    func configure(message: String, systemImage: String?, traits: UITraitCollection) {
        backgroundColor = UIColor(NeiroTheme.surface).resolvedColor(with: traits)
        layer.borderColor = UIColor(NeiroTheme.hairline).resolvedColor(with: traits).cgColor
        label.textColor = UIColor(NeiroTheme.textPrimary).resolvedColor(with: traits)
        label.text = message

        if let systemImage, !systemImage.isEmpty {
            let symbolConfig = UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
            iconView.image = UIImage(systemName: systemImage, withConfiguration: symbolConfig)
            iconView.tintColor = NeiroTheme.accentUIColor.resolvedColor(with: traits)
            iconView.isHidden = false
        } else {
            iconView.image = nil
            iconView.isHidden = true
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
        return CGSize(
            width: size.width + textInsets.left + textInsets.right,
            height: size.height + textInsets.top + textInsets.bottom
        )
    }
}
