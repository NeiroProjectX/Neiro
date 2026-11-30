import SwiftUI

/// 为模态导航容器保留播放条与独立的播放器呈现状态。
private struct ModalMiniPlayerModifier: ViewModifier {
    private let player = AudioPlayerService.shared
    @State private var presentation: ModalPlayerPresentation
    @State private var sourceAnchor: PlayerTransitionSourceAnchor
    @Environment(FloatingPanelCoordinator.self) private var floatingPanel
    @Environment(WindowMiniPlayerOverlay.self) private var miniPlayerOverlay

    private var hasCurrentTrack: Bool { player.currentTrack != nil }

    init() {
        let anchor = PlayerTransitionSourceAnchor()
        _sourceAnchor = State(initialValue: anchor)
        _presentation = State(initialValue: ModalPlayerPresentation(sourceFrameProvider: { anchor.windowFrame }))
    }

    func body(content: Content) -> some View {
        ZStack {
            content
                .allowsHitTesting(!floatingPanel.isPresented)
                .accessibilityHidden(floatingPanel.isPresented)

        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .environment(\.miniPlayerContentInset, hasCurrentTrack ? MiniPlayer.occupiedHeight : 0)
        .background(NeiroTheme.background)
        .background {
            WindowMiniPlayerRegistration(overlay: miniPlayerOverlay, coordinator: presentation.coordinator,
                                         blocked: floatingPanel.isPresented,
                                         canActivate: !presentation.isPresented && !presentation.isDismissing,
                                         anchor: sourceAnchor,
                                         onFrame: { [presentation] frame in
                                             presentation.sourceDidLayout(frame, hasCurrentTrack: AudioPlayerService.shared.currentTrack != nil)
                                         }) { [presentation] frame in
                presentation.present(hasCurrentTrack: AudioPlayerService.shared.currentTrack != nil, sourceFrame: frame)
            }
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
        }
        .fullScreenCover(isPresented: Binding(
            get: { presentation.isPresented },
            set: { if !$0 { presentation.dismissCover() } }
        ), onDismiss: presentation.coverDidDismiss) {
            ModalPlayerCover(presentation: presentation)
        }
        .onChange(of: hasCurrentTrack) { _, hasTrack in
            if hasTrack {
                presentation.playbackBecameAvailable()
            } else {
                presentation.playbackStopped()
            }
        }
        .onDisappear { presentation.cancelPendingActivation() }
    }
}

/// 在原模态之上承载播放器和浮层，避免展开播放器时销毁来源导航。
private struct ModalPlayerCover: View {
    let presentation: ModalPlayerPresentation
    private let player = AudioPlayerService.shared
    @State private var floatingPanel = FloatingPanelCoordinator()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(WindowMiniPlayerOverlay.self) private var miniPlayerOverlay

    var body: some View {
        ZStack {
            PlayerCardTransitionHost(cardProgress: presentation.coordinator.cardProgress,
                                     horizontalProgress: presentation.coordinator.horizontalProgress,
                                     onChildPresentationChange: presentation.setChildPresented,
                                     sourceFrameProvider: { presentation.transitionSource },
                                     onReady: {
                                         presentation.coordinator.reduceMotion = reduceMotion
                                         presentation.coverDidAppear(hasCurrentTrack: player.currentTrack != nil)
                                     }, onUnavailableSource: presentation.dismissCover)
                .opacity(presentation.coordinator.phase == .mini ? 0 : 1)
                .allowsHitTesting(presentation.coordinator.isPlayerPresented && !floatingPanel.isPresented)
                .accessibilityHidden(!presentation.coordinator.isPlayerPresented || floatingPanel.isPresented)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .zIndex(100)
            FloatingPanelHost()
                .zIndex(200)
        }
        .environment(presentation.coordinator)
        .environment(floatingPanel)
        .background {
            WindowMiniPlayerRegistration(overlay: miniPlayerOverlay, coordinator: presentation.coordinator,
                                         blocked: floatingPanel.isPresented || presentation.childPresented,
                                         canActivate: false) { _ in }
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
        }
        .environment(\.miniPlayerContentInset, 0)
        .environment(\.transparentHeaderContext, .screen)
        .presentationBackground(.clear)
        .interactiveDismissDisabled()
        .onAppear {
            presentation.coordinator.reduceMotion = reduceMotion
        }
        .onChange(of: reduceMotion) { _, value in
            presentation.coordinator.reduceMotion = value
        }
        .onChange(of: presentation.coordinator.phase) { _, _ in
            presentation.playerPhaseChanged()
        }
    }
}

extension View {
    /// 每个模态导航容器只挂载一次；推入页面沿用播放条，嵌套模态独立保留上下文。
    func modalMiniPlayer() -> some View {
        modifier(ModalMiniPlayerModifier())
    }
}
