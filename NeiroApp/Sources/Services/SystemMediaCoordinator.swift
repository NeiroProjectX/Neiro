import AVFoundation
import Foundation
import MediaPlayer
import OSLog

/// 自定义音频播放器独占自己的系统媒体会话，避免与 AVKit 附件预览的会话混用。
@MainActor
final class AudioNowPlayingSession: NSObject, MPNowPlayingSessionDelegate {
    let session: MPNowPlayingSession
    var wantsActivation: (() -> Bool)?
    var didBecomeActive: (() -> Void)?
    private var activationInFlight = false
    private static let logger = Logger(subsystem: "Neiro", category: "SystemMedia")

    init(player: AVPlayer) {
        session = MPNowPlayingSession(players: [player])
        super.init()
        // 信息由 AudioPlayerService 的实际播放状态统一发布。
        session.automaticallyPublishesNowPlayingInfo = false
        session.delegate = self
    }

    func activateIfPossible() {
        guard wantsActivation?() == true, !session.isActive,
              session.canBecomeActive, !activationInFlight else { return }
        activationInFlight = true
        session.becomeActiveIfPossible { [weak self] active in
            Task { @MainActor in
                guard let self else { return }
                self.activationInFlight = false
                if active {
                    self.didBecomeActive?()
                } else {
                    Self.logger.error("系统未授予音频播放器 Now Playing 控制权")
                }
            }
        }
    }

    nonisolated func nowPlayingSessionDidChangeCanBecomeActive(_ nowPlayingSession: MPNowPlayingSession) {
        Task { @MainActor [weak self] in self?.activateIfPossible() }
    }

    nonisolated func nowPlayingSessionDidChangeActive(_ nowPlayingSession: MPNowPlayingSession) {
        Task { @MainActor [weak self] in
            guard let self, self.session.isActive else { return }
            self.didBecomeActive?()
        }
    }
}

// MARK: - Interruption and route-change models

/// Records playback intent and identity at interruption start for lifecycle inspection.
/// Recovery uses current intent rather than this snapshot.
struct PreInterruptionSnapshot: Equatable {
    let intent: Bool
    let trackID: String?
    let generation: Int
}

/// Tracks whether an interruption has begun and is awaiting a matching end notification.
enum InterruptionState: Equatable {
    case none
    case began
}

/// Audio route changes relevant to playback behavior.
enum AudioRouteChange: Equatable {
    case none
    case headphonesDisconnected
    case headphonesConnected
    case categoryChanged
    case other
}

// MARK: - Pure decisions

/// Resumes only with system permission and current playback intent, even if the track changed.
enum InterruptionResumeDecision: Equatable {
    case resume
    case doNotResume

    static func resolve(shouldResume: Bool, currentWantsToPlay: Bool) -> InterruptionResumeDecision {
        (shouldResume && currentWantsToPlay) ? .resume : .doNotResume
    }
}

/// Classifies audio route changes; only removal of headphones or Bluetooth counts as a disconnect.
enum AudioRouteChangeResolver {
    static func resolve(reason: AVAudioSession.RouteChangeReason?,
                        previousOutputPortTypes: [AVAudioSession.Port]) -> AudioRouteChange {
        guard let reason else { return .other }
        switch reason {
        case .oldDeviceUnavailable:
            return isHeadphonesOrBluetooth(previousOutputPortTypes) ? .headphonesDisconnected : .other
        case .newDeviceAvailable:
            return .headphonesConnected
        case .categoryChange:
            return .categoryChanged
        default:
            return .other
        }
    }

    static func isHeadphonesOrBluetooth(_ portTypes: [AVAudioSession.Port]) -> Bool {
        let eligible: [AVAudioSession.Port] = [
            .headphones,
            .bluetoothA2DP,
            .bluetoothHFP,
            .bluetoothLE
        ]
        return portTypes.contains { port in eligible.contains { $0 == port } }
    }
}

// MARK: - Player adapter

/// Player operations required by audio-session coordination, isolated to the main actor.
@MainActor
protocol SystemMediaPlayerAdapter: AnyObject {
    // MARK: - Interruption handling

    /// Pauses the player while preserving the user's playback intent.
    func suspendForInterruption()

    /// Resumes the current player item and reports whether activation and playback succeeded.
    @discardableResult
    func resumeFromInterruption() -> Bool

    /// Clears interruption state and aligns playback intent with the actual paused state.
    func clearInterruptionContext()

    /// Whether the user currently intends playback to continue.
    var wantsToPlay: Bool { get }

    /// Whether audio is currently playing, excluding waiting and paused states.
    var isActuallyPlaying: Bool { get }

    /// Identity captured with the pre-interruption state for lifecycle inspection.
    var currentTrackID: String? { get }
    var playbackGeneration: Int { get }

    // MARK: - Route changes

    /// Physically pauses and clears playback intent without emitting a persistence event.
    func pauseForRouteChange()

    /// Notifies the player of the active route outputs after any route change so speaker guard can intervene.
    func handleAudioRouteDidChange(currentOutputPortTypes: [AVAudioSession.Port])

    // MARK: - Media services reset

    /// Rebuilds the current item while preserving its track and position.
    /// When resuming is disallowed, the rebuilt item remains paused until interruption handling permits it.
    func rebuildCurrentItemAfterMediaReset(allowResume: Bool)

    // MARK: - Persistence events

    /// Emits an interruption event using the actual playback state before suspension.
    func sendInterruptionEvent(actual: Bool)

    /// Emits a route-change event before physical pause so the final playing interval can be settled.
    func sendRouteChangeEvent(actual: Bool)

    /// Flushes the pre-reset playback state before the player item is rebuilt.
    func sendMediaServicesResetFlushEvent(actual: Bool)
}

extension SystemMediaPlayerAdapter {
    func handleAudioRouteDidChange(currentOutputPortTypes: [AVAudioSession.Port]) {}
}

/// 禁用内置扬声器策略判断：仅当路由仅剩手机内置扬声器/听筒时拦截。
enum SpeakerPlaybackGuard {
    static func isBuiltInSpeakerOnly(outputs: [AVAudioSession.Port]) -> Bool {
        guard !outputs.isEmpty else { return false }
        return outputs.allSatisfy { $0 == .builtInSpeaker || $0 == .builtInReceiver }
    }
}

// MARK: - System media coordinator

/// Coordinates audio interruptions, output changes, and media resets on the main actor.
/// Settles persistence before physical suspension and restores playback only when current intent permits.
@MainActor
final class SystemMediaCoordinator {

    // MARK: - Player adapter

    /// Weak back-reference avoids a retain cycle with the owning player service.
    weak var playerAdapter: SystemMediaPlayerAdapter?

    // MARK: - Interruption state

    private var interruptionState: InterruptionState = .none
    private var preInterruptionSnapshot: PreInterruptionSnapshot?
    /// Observer ownership is separated from main-actor state so deinitialization can remove tokens.
    private nonisolated let observerBag: ObserverBag

    // MARK: - Initialization

    init(playerAdapter: SystemMediaPlayerAdapter? = nil,
         notificationCenter: NotificationCenter = .default) {
        self.playerAdapter = playerAdapter
        self.observerBag = ObserverBag(notificationCenter: notificationCenter)
    }

    deinit {
        observerBag.stop()
    }

    // MARK: - Observer lifecycle

    /// Registers observers once per lifecycle; callbacks run on the main queue for MainActor.assumeIsolated.
    func start() {
        observerBag.startNotifications(
            interruption: { [weak self] note in MainActor.assumeIsolated { self?.handleInterruption(note) } },
            routeChange: { [weak self] note in MainActor.assumeIsolated { self?.handleRouteChange(note) } },
            mediaServicesReset: { [weak self] _ in MainActor.assumeIsolated { self?.handleMediaServicesWereReset() } })
    }

    /// Removes all notification observers. Safe to call repeatedly or restart observation afterward.
    func stop() {
        observerBag.stop()
    }

    // MARK: - Interruptions

    /// Handles paired interruption notifications; unmatched ends have no effect.
    func handleInterruption(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let typeRaw = uintValue(in: userInfo, for: AVAudioSessionInterruptionTypeKey),
              let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else {
            return
        }
        switch type {
        case .began:
            handleInterruptionBegan()
        case .ended:
            let shouldResume: Bool
            if let optionsRaw = uintValue(in: userInfo, for: AVAudioSessionInterruptionOptionKey) {
                let options = AVAudioSession.InterruptionOptions(rawValue: optionsRaw)
                shouldResume = options.contains(.shouldResume)
            } else {
                shouldResume = false
            }
            handleInterruptionEnded(shouldResume: shouldResume)
        @unknown default:
            break
        }
    }

    private func handleInterruptionBegan() {
        guard let player = playerAdapter else { return }
        // Ignore duplicate begin notifications so this interruption emits only one event.
        guard interruptionState != .began else { return }
        preInterruptionSnapshot = PreInterruptionSnapshot(
            intent: player.wantsToPlay,
            trackID: player.currentTrackID,
            generation: player.playbackGeneration)
        interruptionState = .began
        // Emit before suspension so persistence can settle the final interval of actual playback.
        player.sendInterruptionEvent(actual: player.isActuallyPlaying)
        player.suspendForInterruption()
    }

    private func handleInterruptionEnded(shouldResume: Bool) {
        guard let player = playerAdapter else { return }
        // Require a matching begin so duplicate or unsolicited end notifications stay inert.
        guard case .began = interruptionState else { return }
        let decision = InterruptionResumeDecision.resolve(
            shouldResume: shouldResume,
            currentWantsToPlay: player.wantsToPlay)
        switch decision {
        case .resume:
            let resumed = player.resumeFromInterruption()
            if !resumed {
                // Restore a coherent paused state so the user can retry playback manually.
                player.clearInterruptionContext()
            }
        case .doNotResume:
            player.clearInterruptionContext()
        }
        // End with a non-playing event so interruption duration is excluded from elapsed time.
        player.sendInterruptionEvent(actual: false)
        interruptionState = .none
        preInterruptionSnapshot = nil
    }

    /// 清除系统未及时投递 `.ended` 通知而滞留的中断状态，允许用户主动恢复播放。
    func clearStaleInterruptionState() {
        guard case .began = interruptionState else { return }
        playerAdapter?.sendInterruptionEvent(actual: false)
        interruptionState = .none
        preInterruptionSnapshot = nil
    }

    // MARK: - Route changes

    /// Handles output changes using the previous route to identify headphone removal.
    func handleRouteChange(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let reasonRaw = uintValue(in: userInfo, for: AVAudioSessionRouteChangeReasonKey),
              let reason = AVAudioSession.RouteChangeReason(rawValue: reasonRaw) else {
            return
        }
        let previousOutputPortTypes: [AVAudioSession.Port]
        if let prevRoute = userInfo[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription {
            previousOutputPortTypes = prevRoute.outputs.map { $0.portType }
        } else {
            previousOutputPortTypes = []
        }
        let change = AudioRouteChangeResolver.resolve(
            reason: reason,
            previousOutputPortTypes: previousOutputPortTypes)
        applyRouteChange(change)
        let currentOutputs = AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portType)
        playerAdapter?.handleAudioRouteDidChange(currentOutputPortTypes: currentOutputs)
    }

    internal func applyRouteChange(_ change: AudioRouteChange) {
        guard let player = playerAdapter else { return }
        switch change {
        case .headphonesDisconnected:
            // Emit before pausing to settle only audio that was actually playing.
            player.sendRouteChangeEvent(actual: player.isActuallyPlaying)
            player.pauseForRouteChange()
        case .headphonesConnected, .categoryChanged, .none, .other:
            return
        }
    }

    // MARK: - Media services reset

    /// Flushes playback before rebuilding; an active interruption keeps the rebuilt item paused.
    func handleMediaServicesWereReset() {
        guard let player = playerAdapter else { return }
        let preResetActual = player.isActuallyPlaying
        player.sendMediaServicesResetFlushEvent(actual: preResetActual)
        let allowResume = interruptionState != .began
        player.rebuildCurrentItemAfterMediaReset(allowResume: allowResume)
    }

    // MARK: - Notification parsing

    private func uintValue(in userInfo: [AnyHashable: Any], for key: String) -> UInt? {
        if let value = userInfo[key] as? UInt { return value }
        if let number = userInfo[key] as? NSNumber { return number.uintValue }
        return nil
    }

    // MARK: - Read-only state

    internal var currentInterruptionState: InterruptionState { interruptionState }

    internal var currentPreInterruptionSnapshot: PreInterruptionSnapshot? { preInterruptionSnapshot }
}

// MARK: - Observer ownership

/// Owns observer tokens outside main-actor state so deinitialization can remove them.
/// SAFETY: A lock protects token storage and registration state across lifecycle calls.
final class ObserverBag: @unchecked Sendable {
    private let notificationCenter: NotificationCenter
    private let lock = NSLock()
    private var tokens: [NSObjectProtocol] = []
    private var didStart = false

    init(notificationCenter: NotificationCenter) {
        self.notificationCenter = notificationCenter
    }

    /// Registers and stores tokens in one critical section so stop() cannot miss new observers.
    func startNotifications(
        interruption: @escaping (Notification) -> Void,
        routeChange: @escaping (Notification) -> Void,
        mediaServicesReset: @escaping (Notification) -> Void
    ) {
        lock.lock()
        defer { lock.unlock() }
        guard !didStart else { return }
        let center = notificationCenter
        let t1 = center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main, using: interruption)
        let t2 = center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main, using: routeChange)
        let t3 = center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main, using: mediaServicesReset)
        tokens.append(contentsOf: [t1, t2, t3])
        didStart = true
    }

    /// Removes all registered observers and resets the registration state; safe to call repeatedly.
    func stop() {
        lock.lock()
        let toRemove = tokens
        tokens.removeAll()
        didStart = false
        lock.unlock()
        for token in toRemove { notificationCenter.removeObserver(token) }
    }
}
