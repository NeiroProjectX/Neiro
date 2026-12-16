import SwiftUI
import UIKit

/// 直接挂载于独立顶层窗口的版本更新弹窗，使用轻量系统材质遮罩与合成层动画实现无卡顿呈现。
@MainActor
final class UpdateAvailableWindowPresenter {
    static let shared = UpdateAvailableWindowPresenter()

    private var overlayWindow: UIWindow?
    private var presentationID: UInt64 = 0

    func present(
        release: NeiroReleaseInfo,
        currentVersionDisplay: String,
        onRemindLater: @escaping () -> Void = {},
        onOpenRelease: @escaping (URL) -> Void,
        onSkipVersion: @escaping (String) -> Void
    ) {
        tearDownWindow()
        presentationID &+= 1
        let activeID = presentationID

        guard let scene = Self.foregroundWindowScene() else { return }

        let window = UIWindow(windowScene: scene)
        window.windowLevel = .alert + 1
        window.backgroundColor = .clear
        window.overrideUserInterfaceStyle = Self.interfaceStyle(for: AppearanceSettings.shared.mode)

        let root = UpdateModalHostView(
            release: release,
            currentVersionDisplay: currentVersionDisplay,
            onDismiss: { [weak self] in
                guard let self, self.presentationID == activeID else { return }
                self.dismissWithFade(matching: activeID, completion: onRemindLater)
            },
            onOpenRelease: { [weak self] url in
                guard let self, self.presentationID == activeID else { return }
                self.dismiss(matching: activeID)
                onOpenRelease(url)
            },
            onSkipVersion: { [weak self] tag in
                guard let self, self.presentationID == activeID else { return }
                self.dismissWithFade(matching: activeID) {
                    onSkipVersion(tag)
                }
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

    private func dismissWithFade(matching id: UInt64, completion: @escaping () -> Void) {
        guard presentationID == id else { return }
        guard let window = overlayWindow, !UIAccessibility.isReduceMotionEnabled else {
            tearDownWindow()
            completion()
            return
        }
        UIView.animate(withDuration: 0.16, delay: 0, options: [.curveEaseIn, .allowUserInteraction]) {
            window.alpha = 0
        } completion: { [weak self] _ in
            guard let self, self.presentationID == id else { return }
            self.tearDownWindow()
            completion()
        }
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
        case .system: .unspecified
        case .light: .light
        case .dark: .dark
        }
    }
}

private struct UpdateModalHostView: View {
    let release: NeiroReleaseInfo
    let currentVersionDisplay: String
    let onDismiss: () -> Void
    let onOpenRelease: (URL) -> Void
    let onSkipVersion: (String) -> Void
    let onAppearanceChange: (AppColorMode) -> Void

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var appearance = AppearanceSettings.shared
    @State private var language = LanguagePreference.shared
    @State private var fallbackCoordinator = FloatingPanelCoordinator()
    @State private var isVisible = false
    @State private var isDismissing = false

    private var noteSections: [NeiroReleaseNotesFormatter.Section] {
        NeiroReleaseNotesFormatter.parseSections(from: release.releaseNotesMarkdown)
    }

    private func triggerDismiss(_ action: @escaping () -> Void) {
        guard !isDismissing else { return }
        isDismissing = true
        action()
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
                    .onTapGesture { triggerDismiss(onDismiss) }
                    .accessibilityHidden(true)

                UpdateAlertCard(
                    tagName: release.tagName,
                    currentVersionDisplay: currentVersionDisplay,
                    sections: noteSections,
                    onLater: { triggerDismiss(onDismiss) },
                    onOpenRelease: {
                        triggerDismiss { onOpenRelease(release.pageURL) }
                    },
                    onSkip: {
                        triggerDismiss { onSkipVersion(release.tagName) }
                    }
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
            .accessibilityAction(.escape) { triggerDismiss(onDismiss) }
            .environment(\.panelAvailableWidth, geo.size.width)
            .environment(\.panelVisibleHeight, geo.size.height)
            .environment(fallbackCoordinator)
            .environment(appearance)
            .environment(language)
            .environment(\.locale, language.resolvedLocale)
            .modifier(AppAppearanceModifier(appearance: appearance))
        }
        .onAppear {
            if reduceMotion {
                isVisible = true
            } else {
                withAnimation(.easeOut(duration: 0.18)) {
                    isVisible = true
                }
            }
        }
        .onChange(of: appearance.mode) { _, next in
            onAppearanceChange(next)
        }
    }

    @ViewBuilder
    private var backdropView: some View {
        if reduceTransparency {
            Color.black.opacity(colorScheme == .dark ? 0.56 : 0.34)
        } else {
            Rectangle()
                .fill(.ultraThinMaterial)
                .overlay(Color.black.opacity(colorScheme == .dark ? 0.24 : 0.10))
        }
    }
}

private struct UpdateAlertCard: View {
    private static let altStoreSourceURL = "https://github.com/NeiroProjectX/Neiro/releases/latest/download/altstore-source.json"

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
                ViewThatFits(in: .vertical) {
                    releaseNotesList
                    ScrollView {
                        releaseNotesList
                    }
                    .scrollIndicators(.hidden)
                }
                .frame(maxHeight: 184)
                .background(
                    FloatingPanelTheme.fieldFill,
                    in: RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous)
                        .strokeBorder(NeiroTheme.hairline, lineWidth: 0.5)
                }
                .padding(.bottom, 8)
            }

            HStack(spacing: 8) {
                Text("自签软件源")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(NeiroTheme.textSecondary)
                Spacer(minLength: 8)
                Button {
                    ClipboardFeedback.copy(Self.altStoreSourceURL, message: "已复制软件源")
                } label: {
                    Text("复制源")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(NeiroTheme.accentText)
                        .frame(minHeight: 36)
                        .padding(.horizontal, 4)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 2)
            .padding(.bottom, 8)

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

            HStack(spacing: 10) {
                Rectangle()
                    .fill(LinearGradient(colors: [.clear, NeiroTheme.accentText.opacity(0.48)],
                                         startPoint: .leading, endPoint: .trailing))
                    .frame(height: 0.6)
                UpdateFourPointStar()
                    .fill(NeiroTheme.accentText.opacity(0.82))
                    .frame(width: 10, height: 10)
                Rectangle()
                    .fill(LinearGradient(colors: [NeiroTheme.accentText.opacity(0.48), .clear],
                                         startPoint: .leading, endPoint: .trailing))
                    .frame(height: 0.6)
            }
            .padding(.top, 5)
            .padding(.bottom, 8)
            .accessibilityHidden(true)

            Text(verbatim: "Copyright © 2026 Aizawa")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(NeiroTheme.textTertiary.opacity(0.78))
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 18)
        .padding(.top, 18)
        .padding(.bottom, 14)
        .frame(width: cardWidth)
        .neiroPanelSurface(cornerRadius: NativePanelMetrics.cardCornerRadius)
        .accessibilityElement(children: .contain)
    }

    private var releaseNotesList: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(sections) { section in
                VStack(alignment: .leading, spacing: 4) {
                    if let title = section.title, !title.isEmpty {
                        Text(verbatim: title)
                            .font(.caption.weight(.bold))
                            .foregroundStyle(NeiroTheme.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    ForEach(section.items.indices, id: \.self) { index in
                        HStack(alignment: .top, spacing: 6) {
                            Text(verbatim: "•")
                                .font(.caption)
                                .foregroundStyle(NeiroTheme.textTertiary)
                            Self.formattedNoteText(section.items[index])
                                .font(.caption)
                                .foregroundStyle(NeiroTheme.textSecondary)
                                .tint(NeiroTheme.accentText)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(12)
    }

    private static func formattedNoteText(_ raw: String) -> Text {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace
        )
        if let attributed = try? AttributedString(markdown: raw, options: options) {
            return Text(attributed)
        }
        return Text(verbatim: raw)
    }
}

private struct UpdateFourPointStar: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: 12, y: 1))
        path.addCurve(to: CGPoint(x: 23, y: 12), control1: CGPoint(x: 13.25, y: 8.3), control2: CGPoint(x: 15.7, y: 10.75))
        path.addCurve(to: CGPoint(x: 12, y: 23), control1: CGPoint(x: 15.7, y: 13.25), control2: CGPoint(x: 13.25, y: 15.7))
        path.addCurve(to: CGPoint(x: 1, y: 12), control1: CGPoint(x: 10.75, y: 15.7), control2: CGPoint(x: 8.3, y: 13.25))
        path.addCurve(to: CGPoint(x: 12, y: 1), control1: CGPoint(x: 8.3, y: 10.75), control2: CGPoint(x: 10.75, y: 8.3))
        path.closeSubpath()
        return path.applying(CGAffineTransform(scaleX: rect.width / 24, y: rect.height / 24))
    }
}
