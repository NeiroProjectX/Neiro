import AVFoundation
import MediaPlayer
import Observation
import SwiftUI
import UIKit

/// 双向桥接系统硬件媒体音量与全屏播放器音量滑条；仅在开启「系统音量」时接管输出控制。
@MainActor
@Observable
final class SystemVolumeBridge {
    static let shared = SystemVolumeBridge()

    private(set) var systemVolume: Float = AVAudioSession.sharedInstance().outputVolume

    @ObservationIgnored private var outputVolumeObserver: NSKeyValueObservation?
    @ObservationIgnored private weak var hiddenSlider: UISlider?
    @ObservationIgnored private var lastProgrammaticWriteTime: TimeInterval = 0

    private init() {}

    func startObserving() {
        systemVolume = clampVolume(AVAudioSession.sharedInstance().outputVolume)
        guard outputVolumeObserver == nil else { return }
        outputVolumeObserver = AVAudioSession.sharedInstance().observe(\.outputVolume, options: [.initial, .new]) { [weak self] session, _ in
            let observed = session.outputVolume
            Task { @MainActor [weak self] in
                self?.handleObservedVolume(observed)
            }
        }
    }

    func attachSlider(_ slider: UISlider) {
        hiddenSlider = slider
        startObserving()
    }

    func setSystemVolume(_ value: Float) {
        let clamped = clampVolume(value)
        systemVolume = clamped
        lastProgrammaticWriteTime = ProcessInfo.processInfo.systemUptime
        hiddenSlider?.setValue(clamped, animated: false)
        hiddenSlider?.sendActions(for: .touchUpInside)
    }

    private func handleObservedVolume(_ observed: Float) {
        let clamped = clampVolume(observed)
        let now = ProcessInfo.processInfo.systemUptime
        // 拖动瞬间忽略隐藏滑条回写触发的瞬态 KVO 回弹，避免拇指来回抖动。
        if now - lastProgrammaticWriteTime < 0.15, abs(clamped - systemVolume) > 0.01 {
            return
        }
        if abs(clamped - systemVolume) > 0.002 {
            systemVolume = clamped
        }
    }

    private func clampVolume(_ value: Float) -> Float {
        guard value.isFinite else { return 1 }
        return min(max(value, 0), 1)
    }
}

/// 不可见 `MPVolumeView` 宿主：挂载于真实窗口树以便写入系统音量，同时沿用原有滑条外观。
struct SystemVolumeHiddenHost: UIViewRepresentable {
    func makeUIView(context: Context) -> MPVolumeView {
        let view = MPVolumeView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        view.showsVolumeSlider = true
        view.showsRouteButton = false
        view.alpha = 0.001
        view.isUserInteractionEnabled = false
        attachSliderIfFound(in: view)
        return view
    }

    func updateUIView(_ uiView: MPVolumeView, context: Context) {
        attachSliderIfFound(in: uiView)
    }

    private func attachSliderIfFound(in volumeView: MPVolumeView) {
        if let slider = volumeView.subviews.compactMap({ $0 as? UISlider }).first {
            SystemVolumeBridge.shared.attachSlider(slider)
            return
        }
        Task { @MainActor [weak volumeView] in
            guard let volumeView,
                  let slider = volumeView.subviews.compactMap({ $0 as? UISlider }).first else { return }
            SystemVolumeBridge.shared.attachSlider(slider)
        }
    }
}
