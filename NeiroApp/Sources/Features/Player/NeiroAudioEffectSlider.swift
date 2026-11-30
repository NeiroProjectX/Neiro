import SwiftUI
import UIKit

/// SwiftUI 音效滑杆桥接层，仅将原生控件的规范业务值回写绑定。
struct NeiroAudioEffectSlider: UIViewRepresentable {
    @Binding var value: Float
    let range: ClosedRange<Float>
    let step: Float
    let detents: [Float]
    let title: String
    let valueLabel: String
    var onDetentCapture: ((Float) -> Void)? = nil
    var onEditingChanged: ((Bool) -> Void)? = nil
    @Environment(\.isEnabled) private var isEnabled

    func makeCoordinator() -> Coordinator { Coordinator(value: $value) }

    func makeUIView(context: Context) -> NeiroAudioEffectSliderView {
        let slider = NeiroAudioEffectSliderView()
        slider.addTarget(context.coordinator, action: #selector(Coordinator.valueChanged(_:)), for: .valueChanged)
        slider.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return slider
    }

    func updateUIView(_ slider: NeiroAudioEffectSliderView, context: Context) {
        context.coordinator.value = $value
        slider.configure(value: value, range: range, step: step, detents: detents)
        slider.isEnabled = isEnabled
        slider.tintColor = UIColor(NeiroTheme.accentCrimson)
        slider.accessibilityLabel = title
        slider.accessibilityValue = valueLabel
        slider.onDetentCapture = onDetentCapture
        slider.onEditingChanged = onEditingChanged
    }

    @MainActor
    final class Coordinator: NSObject {
        var value: Binding<Float>
        init(value: Binding<Float>) { self.value = value }

        @objc func valueChanged(_ slider: NeiroAudioEffectSliderView) {
            guard value.wrappedValue != slider.adjustmentValue else { return }
            value.wrappedValue = slider.adjustmentValue
        }
    }
}

/// 基于原生滑轨几何的连续磁吸滑杆，保留抓取偏移并独立判定捕获与释放。
final class NeiroAudioEffectSliderView: UISlider {
    // UISlider.value 可能包含绘制换算误差，不能作为业务发布或去重依据。
    private(set) var adjustmentValue: Float = 0
    /// 仅在拖动新进入节点且规范值已提交后调用，不包含按下、松手或程序回写。
    var onDetentCapture: ((Float) -> Void)?
    /// 拖动开始/结束通知；松手时由上层统一保存最终值。
    var onEditingChanged: ((Bool) -> Void)?
    private var step: Float = 1
    private var detents: [Float] = []
    private var activeDetent: Float?
    private var dragOffset: CGFloat?
    private static let captureDistance: CGFloat = 6
    private static let releaseDistance: CGFloat = 10

    func configure(value: Float, range: ClosedRange<Float>, step: Float, detents: [Float]) {
        precondition(value.isFinite && range.lowerBound.isFinite && range.upperBound.isFinite
                     && range.lowerBound < range.upperBound && step.isFinite && step > 0
                     && detents.allSatisfy(\.isFinite))
        let validDetents = Array(Set(detents.filter { range.contains($0) })).sorted()
        if minimumValue != range.lowerBound || maximumValue != range.upperBound
            || self.step != step || self.detents != validDetents {
            endAdjustment()
        }
        minimumValue = range.lowerBound
        maximumValue = range.upperBound
        self.step = step
        self.detents = validDetents
        adjustmentValue = min(max(value, minimumValue), maximumValue)
        setValue(adjustmentValue, animated: false)
    }

    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        guard super.beginTracking(touch, with: event) else { return false }
        onEditingChanged?(true)
        beginAdjustment(at: touch.location(in: self))
        return true
    }

    override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        guard isEnabled else { return false }
        continueAdjustment(at: touch.location(in: self))
        return true
    }

    override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
        if let touch { continueAdjustment(at: touch.location(in: self), emitsFeedback: false) }
        super.endTracking(touch, with: event)
        endAdjustment()
        onEditingChanged?(false)
    }

    override func cancelTracking(with event: UIEvent?) {
        super.cancelTracking(with: event)
        endAdjustment()
        onEditingChanged?(false)
    }

    func beginAdjustment(at location: CGPoint) {
        guard isEnabled else { return }
        // 以规范值识别已停留的节点，避免重新按下时重复触发捕获反馈。
        activeDetent = detents.first { $0 == adjustmentValue }
        dragOffset = location.x - thumbCenter(for: value)
        continueAdjustment(at: location, emitsFeedback: false)
    }

    func continueAdjustment(at location: CGPoint, emitsFeedback: Bool = true) {
        guard isEnabled, let dragOffset else { return }
        let lowerX = thumbCenter(for: minimumValue)
        let upperX = thumbCenter(for: maximumValue)
        let travel = upperX - lowerX
        guard abs(travel) > 0 else { return }
        let position = location.x - dragOffset
        let fraction = min(max((position - lowerX) / travel, 0), 1)
        let proposed = minimumValue + Float(fraction) * (maximumValue - minimumValue)
        let previousDetent = activeDetent
        commit(magneticValue(proposed, at: position))
        if emitsFeedback, isEnabled, let activeDetent, activeDetent != previousDetent {
            onDetentCapture?(activeDetent)
        }
    }

    func endAdjustment() {
        activeDetent = nil
        dragOffset = nil
    }

    override func accessibilityIncrement() { adjustAccessibility(by: step) }
    override func accessibilityDecrement() { adjustAccessibility(by: -step) }

    private func adjustAccessibility(by increment: Float) {
        guard isEnabled else { return }
        endAdjustment()
        commit(stepped(adjustmentValue + increment))
    }

    private func magneticValue(_ proposed: Float, at position: CGFloat) -> Float {
        if let activeDetent,
           abs(position - thumbCenter(for: activeDetent)) <= radius(for: activeDetent, releasing: true) {
            return activeDetent
        }
        activeDetent = nil
        if let nearest = detents.min(by: {
            abs(position - thumbCenter(for: $0)) < abs(position - thumbCenter(for: $1))
        }), abs(position - thumbCenter(for: nearest)) <= radius(for: nearest, releasing: false) {
            activeDetent = nearest
            return nearest
        }
        return stepped(proposed)
    }

    private func radius(for detent: Float, releasing: Bool) -> CGFloat {
        let center = thumbCenter(for: detent)
        let neighborDistance = detents.filter { $0 != detent }
            .map { abs(thumbCenter(for: $0) - center) }.min() ?? .infinity
        return min(releasing ? Self.releaseDistance : Self.captureDistance,
                   neighborDistance * (releasing ? 0.45 : 0.3))
    }

    private func stepped(_ proposed: Float) -> Float {
        let bounded = min(max(proposed, minimumValue), maximumValue)
        if bounded == minimumValue || bounded == maximumValue { return bounded }
        let rounded = minimumValue + ((bounded - minimumValue) / step).rounded() * step
        return min(max(rounded, minimumValue), maximumValue)
    }

    private func thumbCenter(for value: Float) -> CGFloat {
        thumbRect(forBounds: bounds, trackRect: trackRect(forBounds: bounds), value: value).midX
    }

    private func commit(_ nextValue: Float) {
        let changed = nextValue != adjustmentValue
        adjustmentValue = nextValue
        // UIKit 跟踪可能先移动原生值，即使业务值未变也需校正拇指位置。
        setValue(nextValue, animated: false)
        if changed { sendActions(for: .valueChanged) }
    }
}
