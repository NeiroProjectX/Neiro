import SwiftUI
import Observation

/// 每次打开设置拥有独立导航与浮层；关窗完成前保留旧会话，避免转场中重置子页。
@MainActor
@Observable
final class SettingsPresentation {
    var request: SettingsNavigationSession?
    private var presentedSession: SettingsNavigationSession?

    func present() {
        guard presentedSession == nil else { return }
        let session = SettingsNavigationSession()
        presentedSession = session
        request = session
    }

    func didDismiss() {
        presentedSession?.reset()
        presentedSession = nil
        request = nil
    }
}

@MainActor
@Observable
final class SettingsNavigationSession: Identifiable {
    let id = UUID()
    var path = NavigationPath()
    let floatingPanel = FloatingPanelCoordinator()

    func reset() {
        path = NavigationPath()
        floatingPanel.dismiss()
    }
}

/// 设置所有入口共用的导航宿主；身份只随重新呈现变化，不随内部 push/pop 变化。
struct SettingsView: View {
    @Bindable var session: SettingsNavigationSession

    var body: some View {
        NavigationStack(path: $session.path) {
            LibraryView(isPresentedInSheet: true)
        }
        .tint(NeiroTheme.accentText)
        .modalMiniPlayer()
        .overlay { FloatingPanelHost() }
        .environment(session.floatingPanel)
        .environment(\.transparentHeaderContext, .sheet)
        .presentationBackground(NeiroTheme.background)
        .neiroSheetScrollStabilizer()
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }
}

private struct SettingsSheetModifier: ViewModifier {
    @Bindable var presentation: SettingsPresentation

    func body(content: Content) -> some View {
        content.sheet(item: $presentation.request, onDismiss: presentation.didDismiss) { session in
            // 连同 LibraryView/PreferencesView 的布尔 destination 状态一起创建全新实例。
            SettingsView(session: session).id(session.id)
        }
    }
}

extension View {
    func settingsSheet(_ presentation: SettingsPresentation) -> some View {
        modifier(SettingsSheetModifier(presentation: presentation))
    }
}
