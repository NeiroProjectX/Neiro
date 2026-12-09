import SwiftUI

/// 2D 声像摇杆视图，以触控盘形式调节左右平衡与声场宽度。
struct SoundstageJoystickView: View {
    let balance: Float
    let stereoWidth: Float
    let onUpdate: (Float, Float, Bool) -> Void

    @State private var dragLocation: CGPoint?
    @State private var lastThrottleTime: TimeInterval = 0
    @State private var lastTapTime: TimeInterval = 0

    private let padHeight: CGFloat = 144
    private let cornerRadius: CGFloat = 12
    private let thumbDiameter: CGFloat = 16
    private var thumbRadius: CGFloat { thumbDiameter / 2 }

    init(balance: Float, stereoWidth: Float, onUpdate: @escaping (Float, Float, Bool) -> Void) {
        self.balance = balance
        self.stereoWidth = stereoWidth
        self.onUpdate = onUpdate
    }

    init(effects: AudioEffectGraph) {
        self.balance = effects.settings.balance
        self.stereoWidth = effects.settings.stereoWidth
        self.onUpdate = { b, w, persist in
            effects.setSoundstage(balance: b, stereoWidth: w, persist: persist)
        }
    }

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            ZStack {
                // 内凹触控底板
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(NeiroTheme.background)

                // 刻度背景：十字准星、基准声场环与听者轮廓
                soundstageCanvas(size: size)

                // 摇杆操纵点
                let pos = thumbPosition(in: size)
                Circle()
                    .fill(NeiroTheme.accentCrimson)
                    .frame(width: thumbDiameter, height: thumbDiameter)
                    .overlay(
                        Circle()
                            .strokeBorder(Color.white.opacity(0.4), lineWidth: 1)
                    )
                    .shadow(color: NeiroTheme.accentCrimson.opacity(0.4), radius: 3)
                    .position(pos)
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(NeiroTheme.hairline, lineWidth: 1)
            )
            .highPriorityGesture(makeDragGesture(in: size))
            .simultaneousGesture(
                TapGesture(count: 2).onEnded {
                    resetToDefault()
                }
            )
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(NeiroLocalization.string("声像摇杆"))
            .accessibilityValue(
                String(
                    format: NeiroLocalization.string("左右平衡：%@，声场宽度：%@"),
                    AudioEffectsFormatting.balance(balance),
                    stereoWidth == 1 ? NeiroLocalization.string("原始宽度") : "\(Int((stereoWidth * 100).rounded()))%"
                )
            )
            .accessibilityHint(NeiroLocalization.string("轻点或拖动调整声场，双击复位"))
            .accessibilityAction(named: NeiroLocalization.string("双击复位")) {
                resetToDefault()
            }
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment:
                    let newWidth = min(2.0, stereoWidth + 0.1)
                    onUpdate(balance, newWidth, true)
                case .decrement:
                    let newWidth = max(0.0, stereoWidth - 0.1)
                    onUpdate(balance, newWidth, true)
                @unknown default:
                    break
                }
            }
        }
        .frame(height: padHeight)
    }

    // MARK: - Canvas 线性刻度绘制

    private func soundstageCanvas(size: CGSize) -> some View {
        Canvas { context, canvasSize in
            let centerX = canvasSize.width / 2
            let centerY = canvasSize.height / 2

            // 1. 十字准星（虚线参考轴）
            var hLine = Path()
            hLine.move(to: CGPoint(x: 14, y: centerY))
            hLine.addLine(to: CGPoint(x: canvasSize.width - 14, y: centerY))
            context.stroke(
                hLine,
                with: .color(NeiroTheme.hairline),
                style: StrokeStyle(lineWidth: 1, dash: [4, 4])
            )

            var vLine = Path()
            vLine.move(to: CGPoint(x: centerX, y: 14))
            vLine.addLine(to: CGPoint(x: centerX, y: canvasSize.height - 14))
            context.stroke(
                vLine,
                with: .color(NeiroTheme.hairline),
                style: StrokeStyle(lineWidth: 1, dash: [4, 4])
            )

            // 2. 1.0x 声场环（基准圆环 + 标注）
            let ringRadius: CGFloat = 52
            let ringRect = CGRect(x: centerX - ringRadius, y: centerY - ringRadius,
                                  width: ringRadius * 2, height: ringRadius * 2)
            context.stroke(
                Path(ellipseIn: ringRect),
                with: .color(NeiroTheme.textTertiary.opacity(0.35)),
                style: StrokeStyle(lineWidth: 1, dash: [3, 3])
            )

            let label1x = context.resolve(
                Text("1.0x")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundColor(NeiroTheme.textTertiary.opacity(0.55))
            )
            context.draw(label1x, at: CGPoint(x: centerX + ringRadius + 14, y: centerY))

            // 3. 双耳与听者轮廓
            let headRadius: CGFloat = 13
            let headRect = CGRect(x: centerX - headRadius, y: centerY - headRadius,
                                  width: headRadius * 2, height: headRadius * 2)
            context.stroke(
                Path(ellipseIn: headRect),
                with: .color(NeiroTheme.textTertiary.opacity(0.4)),
                lineWidth: 1.2
            )

            // 左耳轮廓
            var leftEar = Path()
            leftEar.move(to: CGPoint(x: centerX - headRadius, y: centerY - 6))
            leftEar.addCurve(
                to: CGPoint(x: centerX - headRadius, y: centerY + 6),
                control1: CGPoint(x: centerX - headRadius - 6, y: centerY - 5),
                control2: CGPoint(x: centerX - headRadius - 6, y: centerY + 5)
            )
            context.stroke(
                leftEar,
                with: .color(NeiroTheme.textTertiary.opacity(0.5)),
                lineWidth: 1.2
            )

            // 右耳轮廓
            var rightEar = Path()
            rightEar.move(to: CGPoint(x: centerX + headRadius, y: centerY - 6))
            rightEar.addCurve(
                to: CGPoint(x: centerX + headRadius, y: centerY + 6),
                control1: CGPoint(x: centerX + headRadius + 6, y: centerY - 5),
                control2: CGPoint(x: centerX + headRadius + 6, y: centerY + 5)
            )
            context.stroke(
                rightEar,
                with: .color(NeiroTheme.textTertiary.opacity(0.5)),
                lineWidth: 1.2
            )

            // 朝向指示（向前箭头微缺口，朝向 2.0x 方向）
            var nose = Path()
            nose.move(to: CGPoint(x: centerX - 3, y: centerY - headRadius))
            nose.addLine(to: CGPoint(x: centerX, y: centerY - headRadius - 3))
            nose.addLine(to: CGPoint(x: centerX + 3, y: centerY - headRadius))
            context.stroke(
                nose,
                with: .color(NeiroTheme.textTertiary.opacity(0.4)),
                lineWidth: 1.2
            )

            // 声道标记 L / R
            let lText = context.resolve(
                Text("L")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(NeiroTheme.textTertiary.opacity(0.45))
            )
            context.draw(lText, at: CGPoint(x: 18, y: centerY))

            let rText = context.resolve(
                Text("R")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(NeiroTheme.textTertiary.opacity(0.45))
            )
            context.draw(rText, at: CGPoint(x: canvasSize.width - 18, y: centerY))
        }
    }

    // MARK: - 坐标换算与交互

    private func thumbPosition(in size: CGSize) -> CGPoint {
        if let dragLocation {
            let clampedX = min(max(dragLocation.x, thumbRadius), size.width - thumbRadius)
            let clampedY = min(max(dragLocation.y, thumbRadius), size.height - thumbRadius)
            return CGPoint(x: clampedX, y: clampedY)
        }
        let usableWidth = max(1, size.width - thumbDiameter)
        let usableHeight = max(1, size.height - thumbDiameter)
        let normX = CGFloat((balance + 1.0) / 2.0)
        let normY = CGFloat((2.0 - stereoWidth) / 2.0)
        let x = thumbRadius + normX * usableWidth
        let y = thumbRadius + normY * usableHeight
        return CGPoint(x: x, y: y)
    }

    private func coordinates(for location: CGPoint, in size: CGSize) -> (balance: Float, stereoWidth: Float) {
        let usableWidth = max(1, size.width - thumbDiameter)
        let usableHeight = max(1, size.height - thumbDiameter)
        let clampedX = min(max(location.x, thumbRadius), size.width - thumbRadius)
        let clampedY = min(max(location.y, thumbRadius), size.height - thumbRadius)
        let normX = (clampedX - thumbRadius) / usableWidth
        let normY = (clampedY - thumbRadius) / usableHeight
        let newBalance = Float(normX * 2.0 - 1.0)
        let newWidth = Float(2.0 - normY * 2.0)
        return (min(max(newBalance, -1), 1), min(max(newWidth, 0), 2))
    }

    private func makeDragGesture(in size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                dragLocation = value.location
                let coords = coordinates(for: value.location, in: size)
                let now = ProcessInfo.processInfo.systemUptime
                if now - lastThrottleTime >= (1.0 / 30.0) {
                    lastThrottleTime = now
                    onUpdate(coords.balance, coords.stereoWidth, false)
                }
            }
            .onEnded { value in
                let coords = coordinates(for: value.location, in: size)
                dragLocation = nil
                let now = ProcessInfo.processInfo.systemUptime
                let moveDistance = hypot(value.translation.width, value.translation.height)
                if moveDistance < 6 {
                    if now - lastTapTime < 0.35 {
                        lastTapTime = 0
                        resetToDefault()
                        return
                    } else {
                        lastTapTime = now
                    }
                } else {
                    lastTapTime = 0
                }
                onUpdate(coords.balance, coords.stereoWidth, true)
            }
    }

    private func resetToDefault() {
        dragLocation = nil
        withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
            onUpdate(0, 1.0, true)
        }
    }
}
