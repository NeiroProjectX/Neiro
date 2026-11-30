import SwiftUI
import UIKit
import XCTest
@testable import Neiro

@MainActor
final class AudioEffectsControlTests: XCTestCase {
    func testCaptureFeedbackFiresOncePerEntryAfterCanonicalValueIsCommitted() {
        let slider = makeSlider(value: 0, range: -24...12, step: 0.5, detents: [-6, 0, 6])
        var captured: [Float] = []
        slider.onDetentCapture = { [weak slider] detent in
            XCTAssertEqual(slider?.adjustmentValue, detent)
            captured.append(detent)
        }
        let zero = position(0, in: slider)
        slider.beginAdjustment(at: zero)
        slider.continueAdjustment(at: zero.offsetBy(dx: 4))
        XCTAssertTrue(captured.isEmpty, "按住已有节点不算新捕获")
        slider.continueAdjustment(at: zero.offsetBy(dx: 13))
        slider.continueAdjustment(at: zero.offsetBy(dx: 4))
        XCTAssertEqual(captured, [0])
        slider.configure(value: 0, range: -24...12, step: 0.5, detents: [-6, 0, 6])
        for offset: CGFloat in [7, -8, 9, 0, 8] {
            slider.continueAdjustment(at: zero.offsetBy(dx: offset))
        }
        XCTAssertEqual(captured, [0], "停留与配置回写不得连续触发反馈")
        slider.continueAdjustment(at: zero.offsetBy(dx: 13))
        slider.continueAdjustment(at: zero.offsetBy(dx: 4))
        slider.continueAdjustment(at: position(6, in: slider))
        XCTAssertEqual(captured, [0, 0, 6], "重新进入或滑到其他节点各反馈一次")
        slider.endAdjustment()
        slider.beginAdjustment(at: position(6, in: slider))
        slider.continueAdjustment(at: position(6, in: slider))
        XCTAssertEqual(captured, [0, 0, 6])
    }

    func testCaptureFeedbackDoesNotFireForConfigurationVoiceOverReleaseOrDisabledInput() {
        let slider = makeSlider(value: -3, range: -24...12, step: 0.5, detents: [-6, 0, 6])
        var captured: [Float] = []
        slider.onDetentCapture = { captured.append($0) }
        slider.configure(value: 6, range: -24...12, step: 0.5, detents: [-6, 0, 6])
        slider.accessibilityIncrement()
        slider.accessibilityDecrement()
        XCTAssertEqual(slider.adjustmentValue, 6)
        slider.beginAdjustment(at: position(6, in: slider))
        slider.continueAdjustment(at: position(0, in: slider), emitsFeedback: false)
        slider.endAdjustment()
        XCTAssertEqual(slider.adjustmentValue, 0, "松手仍需完成数值吸附")
        slider.isEnabled = false
        slider.beginAdjustment(at: position(0, in: slider))
        slider.continueAdjustment(at: position(-6, in: slider))
        slider.accessibilityIncrement()
        XCTAssertEqual(slider.adjustmentValue, 0)
        XCTAssertTrue(captured.isEmpty)
    }

    func testDraggingMovesActualThumbToDetentAndHysteresisReleasesWithoutSticking() {
        let slider = makeSlider(value: -3, range: -24...12, step: 0.5, detents: [-24, -12, -6, 0, 6, 12])
        var delivered: [Float] = []
        slider.addAction(UIAction { action in
            if let control = action.sender as? NeiroAudioEffectSliderView { delivered.append(control.adjustmentValue) }
        }, for: .valueChanged)
        let zero = position(0, in: slider)
        slider.beginAdjustment(at: position(slider.value, in: slider))
        slider.continueAdjustment(at: zero.offsetBy(dx: 4))
        XCTAssertEqual(slider.value, 0)
        XCTAssertEqual(position(slider.value, in: slider).x, zero.x, accuracy: 0.01,
                       "原生 thumb 必须移动到关键值，不能只修改外层标签或 Binding")
        XCTAssertEqual(delivered, [0])
        for offset: CGFloat in [7, 9, -8, 8] {
            slider.continueAdjustment(at: zero.offsetBy(dx: offset))
            XCTAssertEqual(slider.value, 0, "离开阈值内的触点抖动不应反复脱离磁吸")
            XCTAssertEqual(position(slider.value, in: slider).x, zero.x, accuracy: 0.01)
        }
        XCTAssertEqual(delivered, [0], "吸附区内不重复发布同一业务数值")
        slider.continueAdjustment(at: zero.offsetBy(dx: 13))
        XCTAssertGreaterThan(slider.value, 0)
        XCTAssertGreaterThan(position(slider.value, in: slider).x, zero.x)
        slider.continueAdjustment(at: zero.offsetBy(dx: 8))
        XCTAssertGreaterThan(slider.value, 0, "释放后需重新进入较小的捕获区，不能在边缘反复吸附")
        slider.continueAdjustment(at: zero.offsetBy(dx: 4))
        XCTAssertEqual(slider.value, 0)
    }

    func testOffCenterThumbGrabUsesFixedTouchOffsetAcrossSnaps() {
        let slider = makeSlider(value: -6, range: -24...12, step: 0.5, detents: [-6, 0, 6])
        let gripOffset: CGFloat = 9
        slider.beginAdjustment(at: position(-6, in: slider).offsetBy(dx: gripOffset))
        XCTAssertEqual(slider.value, -6)
        slider.continueAdjustment(at: position(0, in: slider).offsetBy(dx: gripOffset + 4))
        XCTAssertEqual(slider.value, 0)
        slider.continueAdjustment(at: position(0, in: slider).offsetBy(dx: gripOffset + 13))
        XCTAssertGreaterThan(slider.value, 0, "位移须来自绝对触点，不能因 thumb 已吸附而逐帧累积抓取偏移")
    }

    func testNativeTrackingValueIsRestoredWithoutRepublishingAnUnchangedDetent() {
        let slider = makeSlider(value: 0, range: -24...12, step: 0.5, detents: [0])
        var events = 0
        slider.addAction(UIAction { _ in events += 1 }, for: .valueChanged)
        // 模拟 UIKit 在业务事件前更新绘制值，确保未变的业务值仍能校正拇指。
        slider.setValue(0.5, animated: false)
        slider.beginAdjustment(at: position(slider.value, in: slider))
        XCTAssertEqual(slider.adjustmentValue, 0)
        XCTAssertEqual(slider.value, 0)
        XCTAssertEqual(events, 0)
    }

    func testNonuniformDetentsKeepProportionalPositionsAndEveryKeyValueIsReachable() {
        let detents: [Float] = [0, 15, 25, 45, 60, 90]
        let slider = makeSlider(value: 45, range: 0...90, step: 1, detents: detents)
        var delivered: [Float] = []
        slider.addAction(UIAction { action in
            if let control = action.sender as? NeiroAudioEffectSliderView { delivered.append(control.adjustmentValue) }
        }, for: .valueChanged)
        slider.beginAdjustment(at: position(slider.value, in: slider))
        for value in detents {
            let expectedPosition = position(value, in: slider)
            slider.continueAdjustment(at: expectedPosition)
            XCTAssertEqual(slider.adjustmentValue, value, "业务值必须精确等于磁吸节点")
            XCTAssertEqual(slider.value, value, accuracy: 0.00001, "原生值只用于绘制")
            XCTAssertEqual(position(slider.value, in: slider).x, expectedPosition.x, accuracy: 0.01)
            slider.configure(value: value, range: 0...90, step: 1, detents: detents)
            slider.continueAdjustment(at: expectedPosition.offsetBy(dx: 2))
            slider.continueAdjustment(at: expectedPosition)
        }
        XCTAssertEqual(delivered, detents, "浮点回读及SwiftUI回写不能造成重复业务事件")
        let tenDegrees = position(25, in: slider).x - position(15, in: slider).x
        let twentyDegrees = position(45, in: slider).x - position(25, in: slider).x
        XCTAssertEqual(twentyDegrees, tenDegrees * 2, accuracy: 1,
                       "不同间距的关键值须保持比例 允许原生thumb坐标取整产生1点误差")
        let gain = makeSlider(value: -24, range: -24...12, step: 0.5, detents: [0])
        gain.beginAdjustment(at: position(-24, in: gain))
        let middle = CGPoint(x: (position(-24, in: gain).x + position(12, in: gain).x) / 2, y: 22)
        gain.continueAdjustment(at: middle)
        XCTAssertEqual(gain.value, -6, "非对称增益范围的几何中点不能被误当成零点")
    }

    func testActualTrackEndpointsStayReachableWhenStepDoesNotDivideRange() {
        let slider = makeSlider(value: 0, range: 0...1.1, step: 0.3, detents: [])
        slider.beginAdjustment(at: position(0, in: slider))
        slider.continueAdjustment(at: position(1.1, in: slider).offsetBy(dx: 40))
        XCTAssertEqual(slider.value, 1.1)
        slider.continueAdjustment(at: position(0, in: slider).offsetBy(dx: -40))
        XCTAssertEqual(slider.value, 0)
    }

    func testCoordinatorPublishesExactNonzeroDetentAcrossEchoAndVoiceOver() {
        var value: Float = 45
        var delivered: [Float] = []
        let coordinator = NeiroAudioEffectSlider.Coordinator(value: Binding(get: { value }, set: {
            value = $0
            delivered.append($0)
        }))
        let slider = makeSlider(value: value, range: 0...90, step: 1, detents: [0, 25, 45, 90])
        slider.addTarget(coordinator, action: #selector(NeiroAudioEffectSlider.Coordinator.valueChanged(_:)), for: .valueChanged)
        slider.beginAdjustment(at: position(45, in: slider))
        slider.continueAdjustment(at: position(25, in: slider))
        XCTAssertEqual(value, 25)
        XCTAssertEqual(slider.value, 25, accuracy: 0.00001)
        slider.configure(value: value, range: 0...90, step: 1, detents: [0, 25, 45, 90])
        slider.continueAdjustment(at: position(25, in: slider).offsetBy(dx: 2))
        XCTAssertEqual(delivered, [25], "原生绘制回读误差不能进入Binding或触发重复事件")
        slider.accessibilityIncrement()
        XCTAssertEqual(value, 26)
        slider.accessibilityDecrement()
        XCTAssertEqual(value, 25)
        XCTAssertEqual(delivered, [25, 26, 25])
    }

    func testValueEchoDuringDragPreservesLatchButRangeChangeCancelsOldCoordinates() {
        let detents: [Float] = [-6, 0, 6]
        let slider = makeSlider(value: -3, range: -24...12, step: 0.5, detents: detents)
        slider.beginAdjustment(at: position(-3, in: slider))
        slider.continueAdjustment(at: position(0, in: slider).offsetBy(dx: 4))
        slider.configure(value: 0, range: -24...12, step: 0.5, detents: detents)
        slider.continueAdjustment(at: position(0, in: slider).offsetBy(dx: 8))
        XCTAssertEqual(slider.value, 0)
        slider.continueAdjustment(at: position(0, in: slider).offsetBy(dx: 13))
        XCTAssertGreaterThan(slider.value, 0, "SwiftUI 回写吸附值后仍须能继续离开")
        slider.configure(value: 6, range: -10 ... -6, step: 1, detents: [-24, -12, -6, 0])
        XCTAssertEqual(slider.value, -6)
        slider.continueAdjustment(at: position(-10, in: slider))
        XCTAssertEqual(slider.value, -6, "范围改变后不能应用旧拖动的坐标")
        slider.beginAdjustment(at: position(-6, in: slider))
        slider.continueAdjustment(at: position(-10, in: slider))
        XCTAssertEqual(slider.value, -10, "范围外 detent 不得影响实际端点")
    }

    func testVoiceOverChangesNativeValueByOneStepWithoutMagneticCapture() {
        let slider = makeSlider(value: 0, range: -1...1, step: 0.01, detents: [-1, -0.5, 0, 0.5, 1])
        var delivered: [Float] = []
        slider.addAction(UIAction { action in
            if let control = action.sender as? NeiroAudioEffectSliderView { delivered.append(control.adjustmentValue) }
        }, for: .valueChanged)
        slider.beginAdjustment(at: position(0, in: slider))
        slider.accessibilityIncrement()
        XCTAssertEqual(slider.value, 0.01, accuracy: 0.00001)
        slider.accessibilityDecrement()
        XCTAssertEqual(slider.value, 0, accuracy: 0.00001)
        slider.accessibilityDecrement()
        XCTAssertEqual(slider.value, -0.01, accuracy: 0.00001)
        XCTAssertEqual(delivered.count, 3)
        slider.isEnabled = false
        slider.accessibilityIncrement()
        slider.beginAdjustment(at: position(-0.01, in: slider))
        slider.continueAdjustment(at: position(1, in: slider))
        XCTAssertEqual(slider.value, -0.01, accuracy: 0.00001)
        XCTAssertEqual(delivered.count, 3)
    }

    func testHostedControlPublishesSnappedNativeValueAndRemainsDraggableAfterViewUpdate() async throws {
        var value: Float = -3
        let binding = Binding(get: { value }, set: { value = $0 })
        func content() -> AudioEffectAdjustment {
            AudioEffectAdjustment(title: "增益", value: binding, range: -24...12, step: 0.5,
                valueLabel: AudioEffectsFormatting.decibels(value), lowerLabel: "−24 dB", upperLabel: "+12 dB",
                detents: [-24, -12, -6, 0, 6, 12])
        }
        let host = UIHostingController(rootView: content())
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 250)
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        host.view.layoutIfNeeded()
        let slider = try XCTUnwrap(findSlider(in: host.view))
        XCTAssertGreaterThan(slider.bounds.width, 100)
        slider.beginAdjustment(at: position(slider.value, in: slider))
        slider.continueAdjustment(at: position(0, in: slider).offsetBy(dx: 4))
        XCTAssertEqual(slider.value, 0)
        XCTAssertEqual(value, 0)
        host.rootView = content()
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        await Task.yield()
        XCTAssertTrue(findSlider(in: host.view) === slider)
        // 标题会按当前语言解析（键就是中文原文），所以断言不能写死 "增益"：
        // 在英文环境下同一处会解析成 "Gain"。与同一套解析结果比较，断言才在任意语言下成立。
        XCTAssertEqual(slider.accessibilityLabel, NeiroLocalization.string("增益"))
        XCTAssertEqual(slider.accessibilityValue, "0 dB")
        slider.continueAdjustment(at: position(0, in: slider).offsetBy(dx: 8))
        XCTAssertEqual(value, 0)
        slider.continueAdjustment(at: position(0, in: slider).offsetBy(dx: 13))
        XCTAssertGreaterThan(value, 0)
        XCTAssertEqual(value, slider.adjustmentValue)
    }

    private func makeSlider(value: Float, range: ClosedRange<Float>, step: Float,
                            detents: [Float]) -> NeiroAudioEffectSliderView {
        let slider = NeiroAudioEffectSliderView(frame: CGRect(x: 0, y: 0, width: 320, height: 44))
        slider.configure(value: value, range: range, step: step, detents: detents)
        slider.layoutIfNeeded()
        return slider
    }

    private func position(_ value: Float, in slider: UISlider) -> CGPoint {
        let thumb = slider.thumbRect(forBounds: slider.bounds, trackRect: slider.trackRect(forBounds: slider.bounds), value: value)
        return CGPoint(x: thumb.midX, y: thumb.midY)
    }

    private func findSlider(in view: UIView) -> NeiroAudioEffectSliderView? {
        if let slider = view as? NeiroAudioEffectSliderView { return slider }
        return view.subviews.lazy.compactMap { self.findSlider(in: $0) }.first
    }
}

private extension CGPoint {
    func offsetBy(dx: CGFloat) -> CGPoint { CGPoint(x: x + dx, y: y) }
}
