#if DEBUG && NEIRO_INTERACTION_HARNESS
import SwiftUI
import UIKit
import Observation

/// 音效触摸测试宿主，在系统 sheet 内装载面板并隔离音频会话与持久配置。
@MainActor
struct AudioEffectsInteractionFixture: View {
    @State private var player: AudioPlayerService
    @State private var showsEffects = true
    @State private var sliderProbe = AudioEffectsSliderProbe()

    init() {
        let effects = AudioEffectGraph()
        effects.setEnabled(true)
        effects.setGainDB(6)
        effects.setBalance(0.35)
        let player = AudioPlayerService(systemIntegrationEnabled: false, audioEffects: effects)
        player.setSpeed(1.25)
        _player = State(initialValue: player)
    }

    var body: some View {
        VStack(spacing: 16) {
            Text(AudioEffectsFormatting.decibels(player.audioEffects.settings.gainDB))
                .accessibilityIdentifier("fixture-gain")
            Text(AudioEffectsFormatting.balance(player.audioEffects.settings.balance))
                .accessibilityIdentifier("fixture-balance")
            Text(AudioEffectsFormatting.speed(player.speed))
                .accessibilityIdentifier("fixture-speed")
            Text(player.audioEffects.settings.isEnabled ? "音效开启" : "音效关闭")
                .accessibilityIdentifier("fixture-enabled")
            if ProcessInfo.processInfo.arguments.contains("--reset-geometry") {
                Text(sliderProbe.resetReport).font(.caption2)
                    .accessibilityIdentifier("fixture-reset-report")
            }
            Button("打开音效") { showsEffects = true }
        }
        .sheet(isPresented: $showsEffects) {
            AudioEffectsView(player: player)
                .presentationDetents([.large])
                .presentationBackground(NeiroTheme.background)
                .background(AudioEffectsSliderProbeAnchor(probe: sliderProbe))
                .task {
                    guard ProcessInfo.processInfo.arguments.contains("--reset-geometry") else { return }
                    sliderProbe.resetReport = "未读取"
                    while !Task.isCancelled {
                        sliderProbe.captureResetPresentation()
                        do { try await Task.sleep(for: .milliseconds(100)) }
                        catch is CancellationError { return }
                        catch { preconditionFailure("Unexpected probe timer error: \(error)") }
                    }
                }
                .safeAreaInset(edge: .bottom) {
                    if ProcessInfo.processInfo.arguments.contains("--slider-geometry") {
                        VStack(spacing: 2) {
                            Button("读取滑条位置") { sliderProbe.capture() }
                                .accessibilityIdentifier("capture-gain-geometry")
                            Text(sliderProbe.geometry).font(.caption2)
                                .accessibilityIdentifier("gain-geometry")
                        }
                    }
                }
        }
    }
}

/// 测试宿主的 UIKit 几何探针，记录真实拇指坐标和确认面板的呈现归属。
@MainActor @Observable
private final class AudioEffectsSliderProbe {
    @ObservationIgnored weak var anchor: UIView?
    var geometry = "未读取"
    // 模态消失后测试才读取报告，保留最后一次可见面板的测量结果。
    var resetReport = "未读取"

    func captureResetPresentation() {
        guard let anchor, let window = anchor.window, let root = window.rootViewController,
              let sheet = owningController(of: anchor) else { return }
        let controllers = descendants(of: root)
        let alerts = controllers.filter { $0 is UIAlertController }.count
        guard let panel = controllers.compactMap({ $0 as? FittingPanelSectionsController })
            .first(where: { $0.isViewLoaded && $0.view.window === window && !$0.view.bounds.isEmpty }) else {
            if alerts > 0 { resetReport = "system-alert" }
            return
        }
        let frame = panel.view.convert(panel.view.bounds, to: window)
        let sheetFrame = sheet.view.convert(sheet.view.bounds, to: window)
        let traits = sheet.traitCollection
        let expectedWidth = PanelSizing.compactWidth(
            h: traits.horizontalSizeClass == .regular ? .regular : .compact,
            v: traits.verticalSizeClass == .regular ? .regular : .compact,
            available: sheet.view.bounds.width)
        let report: [String: Double] = [
            "systemAlerts": Double(alerts),
            "insideSheet": panel.view.isDescendant(of: sheet.view) && sheet.presentingViewController != nil ? 1 : 0,
            "panelX": Double(frame.minX), "panelY": Double(frame.minY),
            "panelWidth": Double(frame.width), "panelHeight": Double(frame.height),
            "sheetX": Double(sheetFrame.minX), "sheetY": Double(sheetFrame.minY),
            "sheetWidth": Double(sheetFrame.width), "sheetHeight": Double(sheetFrame.height),
            "expectedWidth": Double(expectedWidth)
        ]
        do {
            let data = try JSONSerialization.data(withJSONObject: report, options: .sortedKeys)
            let nextReport = String(decoding: data, as: UTF8.self)
            if resetReport != nextReport { resetReport = nextReport }
        } catch { preconditionFailure("Invalid reset probe geometry: \(error)") }
    }

    func capture() {
        guard let window = anchor?.window,
              let slider = descendants(of: window).compactMap({ $0 as? NeiroAudioEffectSliderView })
                .first(where: { $0.accessibilityLabel == "增益" }) else {
            geometry = "未找到增益滑条"
            return
        }
        func center(_ value: Float) -> CGPoint {
            let thumb = slider.thumbRect(forBounds: slider.bounds,
                                         trackRect: slider.trackRect(forBounds: slider.bounds), value: value)
            return slider.convert(CGPoint(x: thumb.midX, y: thumb.midY), to: window)
        }
        let current = center(slider.value)
        geometry = "\(current.x)|\(current.y)|\(center(0).x)"
    }

    private func descendants(of view: UIView) -> [UIView] {
        view.subviews.flatMap { [$0] + descendants(of: $0) }
    }

    private func descendants(of controller: UIViewController) -> [UIViewController] {
        [controller] + controller.children.flatMap { self.descendants(of: $0) }
            + (controller.presentedViewController.map { self.descendants(of: $0) } ?? [])
    }

    private func owningController(of view: UIView) -> UIViewController? {
        var responder: UIResponder? = view
        while let current = responder {
            if var controller = current as? UIViewController {
                while let parent = controller.parent { controller = parent }
                return controller
            }
            responder = current.next
        }
        return nil
    }
}

/// 为测试探针绑定当前呈现窗口，不参与业务交互。
private struct AudioEffectsSliderProbeAnchor: UIViewRepresentable {
    let probe: AudioEffectsSliderProbe
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        probe.anchor = view
        return view
    }
    func updateUIView(_ uiView: UIView, context: Context) {}
}
#endif
