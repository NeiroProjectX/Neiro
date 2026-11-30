import SwiftUI
import AVKit

/// AVKit owns playback controls, fullscreen presentation, and normal device rotation.
struct NativeVideoPreview: UIViewControllerRepresentable {
    let player: AVPlayer

    func makeUIViewController(context: Context) -> NativeVideoPreviewController {
        NativeVideoPreviewController(player: player)
    }

    func updateUIViewController(_ controller: NativeVideoPreviewController, context: Context) {
        controller.update(player: player)
    }

    static func dismantleUIViewController(_ controller: NativeVideoPreviewController, coordinator: ()) {
        controller.tearDown()
    }
}

@MainActor
final class NativeVideoPreviewController: UIViewController, AVPlayerViewControllerDelegate {
    enum Phase { case inline, entering, fullscreen, exiting }

    let playerViewController = AVPlayerViewController()
    private(set) var player: AVPlayer
    var phase: Phase { fullscreenSession?.phase ?? .inline }

    @MainActor private final class FullscreenSession {
        var phase = Phase.entering
    }

    private var fullscreenSession: FullscreenSession?
    private var isTornDown = false
    private var didFinishTeardown = false

    init(player: AVPlayer) {
        self.player = player
        super.init(nibName: nil, bundle: nil)
        playerViewController.player = player
        playerViewController.delegate = self
        playerViewController.showsPlaybackControls = true
        playerViewController.videoGravity = .resizeAspect
        playerViewController.entersFullScreenWhenPlaybackBegins = false
        playerViewController.exitsFullScreenWhenPlaybackEnds = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        view = UIView()
        view.backgroundColor = .black
        addChild(playerViewController)
        playerViewController.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(playerViewController.view)
        NSLayoutConstraint.activate([
            playerViewController.view.topAnchor.constraint(equalTo: view.topAnchor),
            playerViewController.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            playerViewController.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            playerViewController.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        playerViewController.didMove(toParent: self)
    }

    func update(player newPlayer: AVPlayer) {
        guard !isTornDown else { return }
        if player !== newPlayer {
            player.pause()
            player.replaceCurrentItem(with: nil)
            player = newPlayer
            playerViewController.player = newPlayer
        }
    }

    func playerViewController(_ controller: AVPlayerViewController,
                              willBeginFullScreenPresentationWithAnimationCoordinator coordinator: any UIViewControllerTransitionCoordinator) {
        guard controller === playerViewController, !isTornDown, fullscreenSession == nil else { return }
        let session = FullscreenSession()
        fullscreenSession = session
        _ = coordinator.animate(alongsideTransition: nil) { [self] context in
            if isTornDown {
                finishTeardown(dismissFullscreen: !context.isCancelled)
                return
            }
            guard fullscreenSession === session else { return }
            guard session.phase == .entering else { return }
            guard !context.isCancelled else {
                fullscreenSession = nil
                return
            }
            session.phase = .fullscreen
        }
    }

    func playerViewController(_ controller: AVPlayerViewController,
                              willEndFullScreenPresentationWithAnimationCoordinator coordinator: any UIViewControllerTransitionCoordinator) {
        guard controller === playerViewController, !isTornDown, let session = fullscreenSession else { return }
        guard session.phase != .exiting else { return }
        session.phase = .exiting
        _ = coordinator.animate(alongsideTransition: nil) { [self] context in
            if isTornDown {
                finishTeardown(dismissFullscreen: context.isCancelled)
                return
            }
            guard fullscreenSession === session else { return }
            guard !context.isCancelled else {
                session.phase = .fullscreen
                return
            }
            fullscreenSession = nil
        }
    }

    /// 行内被系统全屏遮盖不会调用这里；只有预览所有者真正拆卸才结束媒体。
    func tearDown() {
        guard !isTornDown else { return }
        let previousPhase = phase
        isTornDown = true
        fullscreenSession = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        playerViewController.delegate = nil
        if previousPhase != .entering && previousPhase != .exiting {
            finishTeardown(dismissFullscreen: previousPhase == .fullscreen)
        }
    }

    private func finishTeardown(dismissFullscreen: Bool) {
        guard !didFinishTeardown else { return }
        didFinishTeardown = true
        let releasePlayer = { [self] in
            playerViewController.player = nil
            if playerViewController.parent === self {
                playerViewController.willMove(toParent: nil)
                playerViewController.view.removeFromSuperview()
                playerViewController.removeFromParent()
            }
        }
        if dismissFullscreen {
            playerViewController.dismiss(animated: false, completion: releasePlayer)
        } else {
            releasePlayer()
        }
    }
}
