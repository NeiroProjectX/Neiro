import SwiftUI
import UIKit

/// 直接挂载于独立顶层窗口的版本更新弹窗，捕获当前窗口高斯模糊背景以在首页或设置表单内就地呈现。
@MainActor
final class UpdateAvailableWindowPresenter {
    static let shared = UpdateAvailableWindowPresenter()

    private var overlayWindow: UIWindow?
    private var presentationID: UInt64 = 0

    func present(
        release: NeiroReleaseInfo,
        currentVersionDisplay: String,
        onOpenRelease: @escaping (URL) -> Void,
        onSkipVersion: @escaping (String) -> Void
    ) {
        tearDownWindow()
        presentationID &+= 1
        let activeID = presentationID

        guard let scene = Self.foregroundWindowScene() else { return }
        let sourceWindow = Self.foregroundKeyWindow(in: scene)
        let blurredBackdrop = UIAccessibility.isReduceTransparencyEnabled
            ? nil
            : sourceWindow.flatMap { try? WorkMenuPageBackdrop.captureBlurredSnapshot(window: $0) }
        let initialBackdropSize = sourceWindow?.bounds.size ?? .zero

        let window = UIWindow(windowScene: scene)
        window.windowLevel = .alert + 1
        window.backgroundColor = .clear
        window.overrideUserInterfaceStyle = Self.interfaceStyle(for: AppearanceSettings.shared.mode)

        let root = UpdateModalHostView(
            release: release,
            currentVersionDisplay: currentVersionDisplay,
            initialBlurredBackdrop: blurredBackdrop,
            initialBackdropSize: initialBackdropSize,
            onDismiss: { [weak self] in
                guard let self, self.presentationID == activeID else { return }
                self.dismiss(matching: activeID)
            },
            onOpenRelease: { [weak self] url in
                guard let self, self.presentationID == activeID else { return }
                self.dismiss(matching: activeID)
                onOpenRelease(url)
            },
            onSkipVersion: { [weak self] tag in
                guard let self, self.presentationID == activeID else { return }
                self.dismiss(matching: activeID)
                onSkipVersion(tag)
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

    func dismissCurrent() {
        presentationID &+= 1
        tearDownWindow()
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

    private static func foregroundKeyWindow(in scene: UIWindowScene) -> UIWindow? {
        scene.windows.first { $0.isKeyWindow && !$0.isHidden } ?? scene.windows.first { !$0.isHidden }
    }

    private static func interfaceStyle(for mode: AppColorMode) -> UIUserInterfaceStyle {
        switch mode {
        case .system: .unspecified
        case .light: .light
        case .dark: .dark
        }
    }
}

private struct UpdateModalHostView: View {
    let release: NeiroReleaseInfo
    let currentVersionDisplay: String
    let initialBlurredBackdrop: UIImage?
    let initialBackdropSize: CGSize
    let onDismiss: () -> Void
    let onOpenRelease: (URL) -> Void
    let onSkipVersion: (String) -> Void
    let onAppearanceChange: (AppColorMode) -> Void

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var colorScheme
    @State private var appearance = AppearanceSettings.shared
    @State private var language = LanguagePreference.shared
    @State private var fallbackCoordinator = FloatingPanelCoordinator()
    @State private var isVisible = false
    @State private var activeBlurredBackdrop: UIImage?

    private var noteSections: [NeiroReleaseNotesFormatter.Section] {
        NeiroReleaseNotesFormatter.parseSections(from: release.releaseNotesMarkdown)
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                backdropView
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
                    .ignoresSafeArea()
                    .opacity(isVisible ? 1 : 0)
                    .contentShape(Rectangle())
                    .onTapGesture { onDismiss() }
                    .accessibilityHidden(true)

                UpdateAlertCard(
                    tagName: release.tagName,
                    currentVersionDisplay: currentVersionDisplay,
                    sections: noteSections,
                    onLater: onDismiss,
                    onOpenRelease: { onOpenRelease(release.pageURL) },
                    onSkip: { onSkipVersion(release.tagName) }
                )
                .background {
                    // 吸收卡片留白区域点击，避免穿透至外部背景误触发关闭。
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
            .accessibilityAction(.escape) { onDismiss() }
            .environment(\.panelAvailableWidth, geo.size.width)
            .environment(\.panelVisibleHeight, geo.size.height)
            .environment(fallbackCoordinator)
            .environment(appearance)
            .environment(language)
            .environment(\.locale, language.resolvedLocale)
            .modifier(AppAppearanceModifier(appearance: appearance))
            .onChange(of: geo.size) { _, newSize in
                if initialBackdropSize != .zero, newSize != initialBackdropSize {
                    activeBlurredBackdrop = nil
                }
            }
        }
        .onAppear {
            activeBlurredBackdrop = reduceTransparency ? nil : initialBlurredBackdrop
            withAnimation(.easeOut(duration: 0.18)) {
                isVisible = true
            }
        }
        .onChange(of: appearance.mode) { _, next in
            activeBlurredBackdrop = nil
            onAppearanceChange(next)
        }
        .onChange(of: colorScheme) { _, _ in
            activeBlurredBackdrop = nil
        }
        .onChange(of: reduceTransparency) { _, reduced in
            if reduced { activeBlurredBackdrop = nil }
        }
    }

    @ViewBuilder
    private var backdropView: some View {
        if !reduceTransparency, let activeBlurredBackdrop {
            Image(uiImage: activeBlurredBackdrop)
                .resizable()
                .scaledToFill()
        } else if reduceTransparency {
            Color.black.opacity(colorScheme == .dark ? 0.52 : 0.32)
        } else {
            Rectangle()
                .fill(.ultraThinMaterial)
        }
    }
}

private struct UpdateAlertCard: View {
    let tagName: String
    let currentVersionDisplay: String
    let sections: [NeiroReleaseNotesFormatter.Section]
    let onLater: () -> Void
    let onOpenRelease: () -> Void
    let onSkip: () -> Void

    @Environment(\.panelAvailableWidth) private var availableWidth

    var body: some View {
        let cardWidth = min(max(0, availableWidth - 36), NativePanelMetrics.maxCardWidth)

        VStack(spacing: 0) {
            Text(verbatim: tagName)
                .font(.caption.weight(.bold))
                .monospacedDigit()
                .foregroundStyle(NeiroTheme.accentText)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .overlay {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(NeiroTheme.accentText, lineWidth: 1.2)
                }
                .padding(.bottom, 10)

            Text("有可用更新")
                .font(.headline.weight(.bold))
                .foregroundStyle(NeiroTheme.textPrimary)
                .multilineTextAlignment(.center)
                .padding(.bottom, 6)

            Text(String(format: NeiroLocalization.string("当前版本 %@ · 来自 NeiroProjectX"), currentVersionDisplay))
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(NeiroTheme.textTertiary)
                .multilineTextAlignment(.center)
                .padding(.bottom, 12)

            if !sections.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(sections) { section in
                            VStack(alignment: .leading, spacing: 4) {
                                if let title = section.title, !title.isEmpty {
                                    Text(verbatim: title)
                                        .font(.caption.weight(.bold))
                                        .foregroundStyle(NeiroTheme.textPrimary)
                                }
                                ForEach(section.items.indices, id: \.self) { index in
                                    HStack(alignment: .top, spacing: 6) {
                                        Text(verbatim: "•")
                                            .font(.caption)
                                            .foregroundStyle(NeiroTheme.textTertiary)
                                        Text(verbatim: section.items[index])
                                            .font(.caption)
                                            .foregroundStyle(NeiroTheme.textSecondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(12)
                }
                .scrollIndicators(.hidden)
                .frame(maxHeight: 168)
                .background(
                    FloatingPanelTheme.fieldFill,
                    in: RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous)
                        .strokeBorder(NeiroTheme.hairline, lineWidth: 0.5)
                }
                .padding(.bottom, 14)
            }

            HStack(spacing: 10) {
                Button {
                    onLater()
                } label: {
                    Text("稍后提醒")
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(CompactSecondaryActionStyle())

                Button {
                    onOpenRelease()
                } label: {
                    Text("前往更新")
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(CompactPrimaryActionStyle())
            }

            Button {
                onSkip()
            } label: {
                Text("跳过此版本")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textTertiary)
                    .frame(maxWidth: .infinity, minHeight: 34)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.top, 4)
        }
        .padding(.horizontal, 18)
        .padding(.top, 18)
        .padding(.bottom, 12)
        .frame(width: cardWidth)
        .neiroPanelSurface(cornerRadius: NativePanelMetrics.cardCornerRadius)
        .accessibilityElement(children: .contain)
    }
}
