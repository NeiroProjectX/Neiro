import SwiftUI
import UIKit

/// 只安装在窗口根部，统一驱动已呈现页面和系统材质，不重建导航。
@MainActor
struct AppAppearanceModifier: ViewModifier {
    let appearance: AppearanceSettings

    func body(content: Content) -> some View {
        content.background {
            WindowAppearanceReader(mode: appearance.mode)
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

/// 只在明暗模式改变的事务中取消颜色插值，其他交互动画仍由原事务驱动。
struct AppearanceChangeTransactionModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content.transaction(value: colorScheme) { transaction in
            transaction.animation = nil
            transaction.disablesAnimations = true
        }
    }
}

private struct WindowAppearanceReader: UIViewRepresentable {
    let mode: AppColorMode

    func makeUIView(context: Context) -> AppearanceView {
        let view = AppearanceView()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: AppearanceView, context: Context) {
        switch mode {
        case .system: view.interfaceStyle = .unspecified
        case .dark: view.interfaceStyle = .dark
        case .light: view.interfaceStyle = .light
        }
    }

    final class AppearanceView: UIView {
        var interfaceStyle: UIUserInterfaceStyle = .unspecified {
            didSet { applyToWindow() }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            applyToWindow()
        }

        private func applyToWindow() {
            guard let window, window.overrideUserInterfaceStyle != interfaceStyle else { return }
            // .unspecified 让已呈现页面恢复跟随系统外观。
            UIView.performWithoutAnimation {
                window.overrideUserInterfaceStyle = interfaceStyle
            }
        }
    }
}
