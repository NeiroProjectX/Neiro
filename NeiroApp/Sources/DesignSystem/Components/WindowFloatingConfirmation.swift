import SwiftUI
import UIKit

/// 直接挂载于独立顶层窗口的屏幕正中确认框，绕开半屏 Sheet 的局部边界限制。
@MainActor
@Observable
final class WindowFloatingConfirmationPresenter {
    private var overlayWindow: UIWindow?
    private var presentationID: UInt64 = 0

    func present(
        title: String,
        message: String,
        confirmTitle: String,
        cancelTitle: String = "取消",
        onConfirm: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        tearDownWindow()
        presentationID &+= 1
        let activeID = presentationID

        guard let scene = Self.foregroundWindowScene() else { return }
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .alert + 1
        window.backgroundColor = .clear
        window.overrideUserInterfaceStyle = Self.interfaceStyle(for: AppearanceSettings.shared.mode)

        let root = WindowConfirmationHostView(
            title: title,
            message: message,
            confirmTitle: confirmTitle,
            cancelTitle: cancelTitle,
            onConfirm: { [weak self] in
                guard let self, self.presentationID == activeID else { return }
                onConfirm()
                self.dismiss(matching: activeID)
            },
            onCancel: { [weak self] in
                guard let self, self.presentationID == activeID else { return }
                onCancel()
                self.dismiss(matching: activeID)
            },
            onAppearanceChange: { [weak window] mode in
                window?.overrideUserInterfaceStyle = Self.interfaceStyle(for: mode)
            }
        )

        let hosting = UIHostingController(rootView: root)
        hosting.view.backgroundColor = .clear
        window.rootViewController = hosting
        overlayWindow = window
        window.makeKeyAndVisible()
    }

    /// 在独立顶层窗口居中呈现自定义浮窗内容（例如 CompactFormPanel），绕开半屏 Sheet 边界。
    func presentPanel<Content: View>(
        dismissOnOutsideTap: Bool = true,
        @ViewBuilder content: @escaping () -> Content
    ) {
        tearDownWindow()
        presentationID &+= 1
        let activeID = presentationID

        guard let scene = Self.foregroundWindowScene() else { return }
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .alert + 1
        window.backgroundColor = .clear
        window.overrideUserInterfaceStyle = Self.interfaceStyle(for: AppearanceSettings.shared.mode)

        let root = WindowCustomPanelHostView(
            dismissOnOutsideTap: dismissOnOutsideTap,
            onDismiss: { [weak self] in
                guard let self, self.presentationID == activeID else { return }
                self.dismiss(matching: activeID)
            },
            onAppearanceChange: { [weak window] mode in
                window?.overrideUserInterfaceStyle = Self.interfaceStyle(for: mode)
            },
            content: content
        )

        let hosting = UIHostingController(rootView: root)
        hosting.view.backgroundColor = .clear
        window.rootViewController = hosting
        overlayWindow = window
        window.makeKeyAndVisible()
    }

    func dismissCurrent(afterDismiss: (@MainActor () -> Void)? = nil) {
        presentationID &+= 1
        tearDownWindow()
        if let afterDismiss {
            Task { @MainActor in
                afterDismiss()
            }
        }
    }

    private func dismiss(matching id: UInt64) {
        guard presentationID == id else { return }
        tearDownWindow()
    }

    private func tearDownWindow() {
        overlayWindow?.isHidden = true
        overlayWindow?.rootViewController = nil
        overlayWindow = nil
    }

    private static func foregroundWindowScene() -> UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
    }

    private static func interfaceStyle(for mode: AppColorMode) -> UIUserInterfaceStyle {
        switch mode {
        case .system: return .unspecified
        case .light: return .light
        case .dark: return .dark
        }
    }
}

private struct WindowConfirmationHostView: View {
    let title: String
    let message: String
    let confirmTitle: String
    let cancelTitle: String
    let onConfirm: () -> Void
    let onCancel: () -> Void
    let onAppearanceChange: (AppColorMode) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var appearance = AppearanceSettings.shared
    @State private var language = LanguagePreference.shared
    @State private var fallbackCoordinator = FloatingPanelCoordinator()
    @State private var isVisible = false

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black.opacity(isVisible ? (colorScheme == .dark ? 0.42 : 0.22) : 0)
                    .ignoresSafeArea()
                    .onTapGesture {
                        onCancel()
                    }
                    .accessibilityHidden(true)

                FloatingConfirmationPanel(
                    title: title,
                    message: message,
                    confirmTitle: confirmTitle,
                    cancelTitle: cancelTitle,
                    onConfirm: onConfirm,
                    onCancel: onCancel
                )
                .background {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { }
                        .accessibilityHidden(true)
                }
                .opacity(isVisible ? 1 : 0)
                .scaleEffect(isVisible ? 1 : 0.96)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            .accessibilityElement(children: .contain)
            .accessibilityAddTraits(.isModal)
            .accessibilityAction(.escape) {
                onCancel()
            }
            .environment(\.panelAvailableWidth, geo.size.width)
            .environment(\.panelVisibleHeight, geo.size.height)
            .environment(fallbackCoordinator)
            .environment(appearance)
            .environment(language)
            .environment(\.locale, language.resolvedLocale)
            .modifier(AppAppearanceModifier(appearance: appearance))
        }
        .onAppear {
            withAnimation(.easeOut(duration: 0.18)) {
                isVisible = true
            }
        }
        .onChange(of: appearance.mode) { _, next in
            onAppearanceChange(next)
        }
    }
}

private struct WindowCustomPanelHostView<Content: View>: View {
    let dismissOnOutsideTap: Bool
    let onDismiss: () -> Void
    let onAppearanceChange: (AppColorMode) -> Void
    @ViewBuilder var content: () -> Content

    @Environment(\.colorScheme) private var colorScheme
    @State private var appearance = AppearanceSettings.shared
    @State private var language = LanguagePreference.shared
    @State private var fallbackCoordinator = FloatingPanelCoordinator()
    @State private var isVisible = false

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black.opacity(isVisible ? (colorScheme == .dark ? 0.42 : 0.22) : 0)
                    .ignoresSafeArea()
                    .onTapGesture {
                        guard dismissOnOutsideTap else { return }
                        onDismiss()
                    }
                    .accessibilityHidden(true)

                content()
                    .background {
                        Color.clear
                            .contentShape(Rectangle())
                            .onTapGesture { }
                            .accessibilityHidden(true)
                    }
                    .opacity(isVisible ? 1 : 0)
                    .scaleEffect(isVisible ? 1 : 0.96)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            .accessibilityElement(children: .contain)
            .accessibilityAddTraits(.isModal)
            .accessibilityAction(.escape) {
                guard dismissOnOutsideTap else { return }
                onDismiss()
            }
            .environment(\.panelAvailableWidth, geo.size.width)
            .environment(\.panelVisibleHeight, geo.size.height)
            .environment(fallbackCoordinator)
            .environment(appearance)
            .environment(language)
            .environment(\.locale, language.resolvedLocale)
            .modifier(AppAppearanceModifier(appearance: appearance))
        }
        .onAppear {
            withAnimation(.easeOut(duration: 0.18)) {
                isVisible = true
            }
        }
        .onChange(of: appearance.mode) { _, next in
            onAppearanceChange(next)
        }
    }
}

private struct WindowFloatingConfirmationModifier: ViewModifier {
    let title: String
    @Binding var isPresented: Bool
    let message: String
    let confirmTitle: String
    let cancelTitle: String
    let onConfirm: () -> Void

    @State private var presenter = WindowFloatingConfirmationPresenter()

    func body(content: Content) -> some View {
        content
            .onChange(of: isPresented, initial: true) { _, visible in
                if visible {
                    presenter.present(
                        title: title,
                        message: message,
                        confirmTitle: confirmTitle,
                        cancelTitle: cancelTitle,
                        onConfirm: {
                            onConfirm()
                            isPresented = false
                        },
                        onCancel: {
                            isPresented = false
                        }
                    )
                } else {
                    presenter.dismissCurrent()
                }
            }
            .onDisappear {
                presenter.dismissCurrent()
                if isPresented {
                    isPresented = false
                }
            }
    }
}

extension View {
    func windowFloatingConfirmation(
        _ title: String,
        isPresented: Binding<Bool>,
        message: String,
        confirmTitle: String,
        cancelTitle: String = "取消",
        onConfirm: @escaping () -> Void
    ) -> some View {
        modifier(
            WindowFloatingConfirmationModifier(
                title: title,
                isPresented: isPresented,
                message: message,
                confirmTitle: confirmTitle,
                cancelTitle: cancelTitle,
                onConfirm: onConfirm
            )
        )
    }
}
