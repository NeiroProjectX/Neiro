import SwiftUI

/// 冷启动品牌开屏页：融合星夜日食轨迹、轻柔双弦余韵波与雾化渐隐转场，并以 0.618 黄金比例锚定主视觉。
struct LaunchSplashView: View {
    let onFinish: @MainActor () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var launchDate: Date?
    @State private var didNotifyCompletion = false

    var body: some View {
        TimelineView(.animation(minimumInterval: nil, paused: didNotifyCompletion)) { timeline in
            let elapsed = resolvedElapsed(at: timeline.date)
            let frame = LaunchSplashChoreography.frame(at: elapsed)

            GeometryReader { geo in
                let offsetY = LaunchSplashLayoutMetrics.heroOffsetY(containerHeight: geo.size.height)

                ZStack {
                    NeiroTheme.background
                        .ignoresSafeArea()

                    ambientGlow(frame: frame, offsetY: offsetY)
                    heroLockup(frame: frame)
                        .offset(y: offsetY)

                    VStack {
                        Spacer()
                        editorialFooter(frame: frame)
                            .padding(.bottom, 16)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .opacity(frame.overlayOpacity)
                .blur(radius: frame.overlayBlur)
                .allowsHitTesting(frame.overlayOpacity > 0.25)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: "Neiro"))
        .onAppear {
            if launchDate == nil {
                launchDate = Date()
            }
            if reduceMotion {
                completeIfNeeded()
            }
        }
        .onChange(of: reduceMotion) { _, isReduced in
            if isReduced {
                completeIfNeeded()
            }
        }
        .task {
            guard !reduceMotion else {
                completeIfNeeded()
                return
            }
            let totalNs = UInt64((LaunchSplashChoreography.totalDuration * 1_000_000_000).rounded())
            try? await Task.sleep(nanoseconds: totalNs)
            guard !Task.isCancelled else { return }
            completeIfNeeded()
        }
    }

    // MARK: - 主视觉与分镜组件

    private func ambientGlow(frame: LaunchSplashFrame, offsetY: CGFloat) -> some View {
        let baseOpacity = colorScheme == .dark ? 0.22 : 0.16
        return Circle()
            .fill(
                RadialGradient(
                    gradient: Gradient(stops: [
                        .init(color: NeiroTheme.accentText.opacity(baseOpacity), location: 0),
                        .init(color: NeiroTheme.accentText.opacity(baseOpacity * 0.24), location: 0.48),
                        .init(color: .clear, location: 0.74)
                    ]),
                    center: .center,
                    startRadius: 0,
                    endRadius: 170
                )
            )
            .frame(width: 340, height: 340)
            .scaleEffect(frame.glowScale)
            .opacity(frame.glowOpacity)
            .offset(y: offsetY - 22)
            .allowsHitTesting(false)
    }

    private func heroLockup(frame: LaunchSplashFrame) -> some View {
        VStack(spacing: 16) {
            ZStack {
                eclipseOrbitLayer(frame: frame)
                stardustLayer(frame: frame)
                emblemLayer(frame: frame)
                sparkStarLayer(frame: frame)
            }
            .frame(width: 240, height: 184)

            acousticWaveCanvas(frame: frame)
                .frame(width: 176, height: 28)

            // 保留轻量 UI 无衬线中字重并拉宽字距，兼顾首页标题连续性与呼吸感。
            Text(verbatim: "Neiro")
                .font(.system(size: 34, weight: .medium))
                .tracking(3.8)
                .foregroundStyle(NeiroTheme.textPrimary)
                .opacity(frame.wordmarkOpacity)
                .blur(radius: frame.wordmarkBlur)
                .padding(.top, 2)
        }
    }

    private func eclipseOrbitLayer(frame: LaunchSplashFrame) -> some View {
        ZStack {
            taperedArc(
                trimEnd: 0.32,
                peakOpacity: 0.95,
                midOpacity: 0.35,
                lineWidth: 1.7,
                diameter: 152
            )
            .rotationEffect(.degrees(frame.outerArcDegrees))
            .opacity(frame.outerArcOpacity)

            taperedArc(
                trimEnd: 0.30,
                peakOpacity: 0.86,
                midOpacity: 0.22,
                lineWidth: 1.2,
                diameter: 132
            )
            .scaleEffect(x: -1, y: 1)
            .rotationEffect(.degrees(frame.innerArcDegrees))
            .opacity(frame.innerArcOpacity)

            Circle()
                .stroke(NeiroTheme.accentText.opacity(frame.innerHaloOpacity), lineWidth: 0.6)
                .frame(width: 122, height: 122)
        }
    }

    // trim 起点避开 0°/360° 接缝，防止圆帽跨过接缝误取到高亮尾端色。
    private func taperedArc(
        trimEnd: Double,
        peakOpacity: Double,
        midOpacity: Double,
        lineWidth: CGFloat,
        diameter: CGFloat
    ) -> some View {
        let accent = NeiroTheme.accentText
        return Circle()
            .trim(from: 0.03, to: trimEnd)
            .stroke(
                AngularGradient(
                    gradient: Gradient(stops: [
                        .init(color: .clear, location: 0.0),
                        .init(color: .clear, location: 0.03),
                        .init(color: accent.opacity(midOpacity), location: (0.03 + trimEnd) * 0.52),
                        .init(color: accent.opacity(peakOpacity), location: trimEnd),
                        .init(color: accent.opacity(peakOpacity), location: min(0.95, trimEnd + 0.04)),
                        .init(color: .clear, location: min(0.98, trimEnd + 0.14))
                    ]),
                    center: .center
                ),
                style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
            )
            .frame(width: diameter, height: diameter)
    }

    private func stardustLayer(frame: LaunchSplashFrame) -> some View {
        let accent = NeiroTheme.accentText
        return Canvas { context, size in
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            for particle in frame.stardust {
                guard particle.opacity > 0.004 else { continue }
                let point = CGPoint(x: center.x + particle.x, y: center.y + particle.y)
                if particle.isStar {
                    let starRect = CGRect(
                        x: point.x - 4 * particle.scale,
                        y: point.y - 4 * particle.scale,
                        width: 8 * particle.scale,
                        height: 8 * particle.scale
                    )
                    let path = LaunchFourPointStar().path(in: starRect)
                    context.fill(path, with: .color(accent.opacity(particle.opacity)))
                } else {
                    let dotRect = CGRect(
                        x: point.x - particle.dotRadius,
                        y: point.y - particle.dotRadius,
                        width: particle.dotRadius * 2,
                        height: particle.dotRadius * 2
                    )
                    context.fill(Path(ellipseIn: dotRect), with: .color(accent.opacity(particle.opacity)))
                }
            }
        }
        .frame(width: 240, height: 184)
        .allowsHitTesting(false)
    }

    private func emblemLayer(frame: LaunchSplashFrame) -> some View {
        ZStack {
            Image("NeiroLogo")
                .resizable()
                .scaledToFill()
                .frame(width: 112, height: 112)
                .clipShape(Circle())
                .mask {
                    Circle()
                        .frame(width: 112, height: 112)
                        .scaleEffect(frame.maskRadiusRatio)
                }

            Circle()
                .strokeBorder(NeiroTheme.accentText.opacity(frame.rimOpacity), lineWidth: 1.15)
                .frame(width: 112, height: 112)

            taperedArc(
                trimEnd: 0.25,
                peakOpacity: 0.95,
                midOpacity: 0.35,
                lineWidth: 2.0,
                diameter: 112
            )
            .rotationEffect(.degrees(frame.rimSweepDegrees))
            .opacity(frame.rimSweepOpacity)
        }
        .scaleEffect(frame.emblemScale)
    }

    private func sparkStarLayer(frame: LaunchSplashFrame) -> some View {
        LaunchFourPointStar()
            .fill(NeiroTheme.accentText)
            .frame(width: 22, height: 22)
            .shadow(color: NeiroTheme.accentText.opacity(0.55), radius: 5)
            .scaleEffect(frame.starScale)
            .rotationEffect(.degrees(frame.starRotationDegrees))
            .opacity(frame.starOpacity)
    }

    private func acousticWaveCanvas(frame: LaunchSplashFrame) -> some View {
        let accent = NeiroTheme.accentText
        return Canvas { context, size in
            let midX = size.width / 2
            let midY = size.height / 2
            let primaryPath = LaunchSplashChoreography.wavePath(
                centerX: midX,
                centerY: midY,
                halfWidth: 64,
                amplitude: frame.wavePrimaryAmplitude,
                frequency: 2.2,
                phase: frame.wavePrimaryPhase,
                envelopePower: 1.8
            )
            let secondaryPath = LaunchSplashChoreography.wavePath(
                centerX: midX,
                centerY: midY,
                halfWidth: 54,
                amplitude: frame.waveSecondaryAmplitude,
                frequency: 1.6,
                phase: frame.waveSecondaryPhase,
                envelopePower: 1.8
            )

            if frame.waveGlowOpacity > 0.005 {
                context.drawLayer { glowContext in
                    glowContext.addFilter(.blur(radius: 2.2))
                    glowContext.stroke(
                        primaryPath,
                        with: .color(accent.opacity(frame.waveGlowOpacity)),
                        style: StrokeStyle(lineWidth: 2.8, lineCap: .round, lineJoin: .round)
                    )
                }
            }
            if frame.waveSecondaryOpacity > 0.005 {
                context.stroke(
                    secondaryPath,
                    with: .color(accent.opacity(frame.waveSecondaryOpacity)),
                    style: StrokeStyle(lineWidth: 0.95, lineCap: .round, lineJoin: .round)
                )
            }
            if frame.wavePrimaryOpacity > 0.005 {
                context.stroke(
                    primaryPath,
                    with: .color(accent.opacity(frame.wavePrimaryOpacity)),
                    style: StrokeStyle(lineWidth: 1.45, lineCap: .round, lineJoin: .round)
                )
            }
        }
        .mask {
            LinearGradient(
                gradient: Gradient(stops: [
                    .init(color: .clear, location: 0),
                    .init(color: .white, location: 0.18),
                    .init(color: .white, location: 0.82),
                    .init(color: .clear, location: 1)
                ]),
                startPoint: .leading,
                endPoint: .trailing
            )
        }
    }

    private func editorialFooter(frame: LaunchSplashFrame) -> some View {
        VStack(spacing: 9) {
            HStack(spacing: 12) {
                fadingRule(towardCenter: true)
                    .scaleEffect(x: frame.dividerProgress, y: 1, anchor: .trailing)
                    .opacity(frame.dividerOpacity)

                LaunchFourPointStar()
                    .fill(NeiroTheme.accentText)
                    .frame(width: 15, height: 15)
                    .scaleEffect(frame.dividerStarScale)
                    .rotationEffect(.degrees(frame.dividerStarDegrees))
                    .opacity(frame.dividerStarOpacity)

                fadingRule(towardCenter: false)
                    .scaleEffect(x: frame.dividerProgress, y: 1, anchor: .leading)
                    .opacity(frame.dividerOpacity)
            }
            .frame(width: 204)
            .padding(.bottom, 2)

            (Text(verbatim: "Copyright © 2026 ")
                .foregroundStyle(NeiroTheme.textSecondary)
             + Text(verbatim: "Aizawa")
                .fontWeight(.semibold)
                .foregroundStyle(NeiroTheme.textPrimary))
                .font(.system(size: 12, design: .serif))
                .tracking(0.6)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .opacity(frame.copyrightOpacity)

            Text(verbatim: "NEIRO · PRIVATE AUDIO SPACE")
                .font(.system(size: 9.5, weight: .medium))
                .tracking(2.2)
                .foregroundStyle(NeiroTheme.textTertiary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .opacity(frame.sublineOpacity)
        }
    }

    private func fadingRule(towardCenter: Bool) -> some View {
        Rectangle()
            .fill(
                LinearGradient(
                    colors: towardCenter ? [.clear, NeiroTheme.accentText] : [NeiroTheme.accentText, .clear],
                    startPoint: .leading,
                    endPoint: .trailing
                )
            )
            .frame(height: 1)
    }

    // MARK: - 时序状态

    private func resolvedElapsed(at date: Date) -> TimeInterval {
        guard !reduceMotion, let launchDate else {
            return LaunchSplashChoreography.peakDuration
        }
        return min(max(0, date.timeIntervalSince(launchDate)), LaunchSplashChoreography.totalDuration)
    }

    private func completeIfNeeded() {
        guard !didNotifyCompletion else { return }
        didNotifyCompletion = true
        onFinish()
    }
}

private struct LaunchSplashActiveKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// 标记当前窗口是否正处于冷启动开屏覆盖期间，用于延后原生窗口迷你播放条显现。
    var isLaunchSplashActive: Bool {
        get { self[LaunchSplashActiveKey.self] }
        set { self[LaunchSplashActiveKey.self] = newValue }
    }
}

/// 复用 `AboutFourPointStar` 的对称四角星几何路径。
private struct LaunchFourPointStar: Shape {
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

// MARK: - 0.618 黄金比例布局计算

/// 计算开屏主视觉在不同屏幕尺寸下的垂直黄金分割偏移，避免顶栏过空或与底栏拥挤。
enum LaunchSplashLayoutMetrics {
    static func heroOffsetY(containerHeight: Double) -> Double {
        guard containerHeight > 0 else { return 0 }
        // 光学黄金重心落在安全区域由下往上 0.618 处（由上往下 0.382）。
        let targetCenterY = containerHeight * 0.382
        let idealOffset = targetCenterY - containerHeight * 0.5
        let minOffset = 128.0 - containerHeight * 0.5
        let maxOffset = (containerHeight - 236.0) - containerHeight * 0.5
        if minOffset <= maxOffset {
            return min(max(idealOffset, minOffset), maxOffset)
        }
        return idealOffset
    }
}

// MARK: - 确定性动画时序模型

struct LaunchSplashStardustState: Sendable, Equatable {
    let x: Double
    let y: Double
    let scale: Double
    let dotRadius: Double
    let isStar: Bool
    let opacity: Double
}

struct LaunchSplashFrame: Sendable {
    let starScale: Double
    let starRotationDegrees: Double
    let starOpacity: Double
    let glowScale: Double
    let glowOpacity: Double
    let maskRadiusRatio: Double
    let emblemScale: Double
    let rimOpacity: Double
    let rimSweepDegrees: Double
    let rimSweepOpacity: Double
    let outerArcDegrees: Double
    let outerArcOpacity: Double
    let innerArcDegrees: Double
    let innerArcOpacity: Double
    let innerHaloOpacity: Double
    let stardust: [LaunchSplashStardustState]
    let wavePrimaryAmplitude: Double
    let waveSecondaryAmplitude: Double
    let wavePrimaryPhase: Double
    let waveSecondaryPhase: Double
    let wavePrimaryOpacity: Double
    let waveSecondaryOpacity: Double
    let waveGlowOpacity: Double
    let wordmarkOpacity: Double
    let wordmarkBlur: Double
    let dividerProgress: Double
    let dividerOpacity: Double
    let dividerStarScale: Double
    let dividerStarDegrees: Double
    let dividerStarOpacity: Double
    let copyrightOpacity: Double
    let sublineOpacity: Double
    let overlayOpacity: Double
    let overlayBlur: Double
    let isFinished: Bool
}

/// 纯函数时间线求值器：保证 60/120fps 逐帧曲线与单测校验完全一致。
enum LaunchSplashChoreography {
    static let peakDuration: TimeInterval = 1.78
    static let fadeOutDuration: TimeInterval = 0.64
    static let totalDuration: TimeInterval = peakDuration + fadeOutDuration

    private struct StardustSeed: Sendable {
        let angle0: Double
        let radius0: Double
        let radius1: Double
        let dotRadius: Double
        let isStar: Bool
    }

    private static let stardustSeeds: [StardustSeed] = [
        StardustSeed(angle0: -2.40, radius0: 118, radius1: 80, dotRadius: 2.2, isStar: true),
        StardustSeed(angle0: -0.70, radius0: 126, radius1: 86, dotRadius: 1.8, isStar: false),
        StardustSeed(angle0: 0.45, radius0: 112, radius1: 77, dotRadius: 2.5, isStar: true),
        StardustSeed(angle0: 1.55, radius0: 124, radius1: 88, dotRadius: 1.5, isStar: false),
        StardustSeed(angle0: 2.35, radius0: 120, radius1: 83, dotRadius: 2.0, isStar: true),
        StardustSeed(angle0: 3.10, radius0: 114, radius1: 75, dotRadius: 1.4, isStar: false),
        StardustSeed(angle0: -1.45, radius0: 130, radius1: 91, dotRadius: 1.6, isStar: false),
        StardustSeed(angle0: 0.95, radius0: 128, radius1: 92, dotRadius: 1.7, isStar: true)
    ]

    static func frame(at elapsed: TimeInterval) -> LaunchSplashFrame {
        let clamped = min(max(0, elapsed), totalDuration)
        let exitRaw = window(clamped, start: peakDuration, end: totalDuration)
        let exitProgress = easeSymmetric(exitRaw)

        let starIn = easeOutExpo(window(clamped, start: 0, end: 0.23))
        let starOut = easeSymmetric(window(clamped, start: 0.23, end: 0.44))
        let starScale = starIn < 1 ? lerp(0.18, 1.32, starIn) : lerp(1.32, 0.0, starOut)
        let starRotation = lerp(-36, 18, easeSymmetric(window(clamped, start: 0, end: 0.44)))
        let starOpacity = clamped < 0.23 ? starIn : (1 - starOut)

        let glowIn = easeOutExpo(window(clamped, start: 0.14, end: 1.08))
        let glowScale = lerp(0.55, 1.06, glowIn)
        let glowOpacity = lerp(0, 0.92, glowIn) * (1 - exitProgress)

        let maskRatio = lerp(0, 1.12, easeOutExpo(window(clamped, start: 0.21, end: 0.76)))
        let popWindow = window(clamped, start: 0.21, end: 0.84)
        let emblemScale: Double
        if popWindow <= 0 {
            emblemScale = 0.88
        } else if popWindow < 0.25 {
            emblemScale = lerp(0.88, 0.84, easeSymmetric(popWindow / 0.25))
        } else {
            emblemScale = lerp(0.84, 1.0, easeSpring((popWindow - 0.25) / 0.75))
        }

        let rimOpacity = easeSettle(window(clamped, start: 0.36, end: 0.86)) * 0.28
        let sweepProgress = easeSymmetric(window(clamped, start: 0.36, end: 1.28))
        let rimSweepDegrees = lerp(-140, 165, sweepProgress)
        let rimSweepOpacity: Double
        if sweepProgress <= 0 {
            rimSweepOpacity = 0
        } else if sweepProgress < 0.2 {
            rimSweepOpacity = lerp(0, 0.86, sweepProgress / 0.2)
        } else {
            rimSweepOpacity = lerp(0.86, 0.16, (sweepProgress - 0.2) / 0.8)
        }

        let arcOuter = easeOutExpo(window(clamped, start: 0.28, end: 1.42))
        let arcInner = easeOutExpo(window(clamped, start: 0.38, end: 1.50))
        let outerArcDegrees = lerp(-165, 25, arcOuter)
        let outerArcOpacity = easeSettle(window(clamped, start: 0.28, end: 0.64)) * 0.88
        let innerArcDegrees = lerp(150, -35, arcInner)
        let innerArcOpacity = easeSettle(window(clamped, start: 0.38, end: 0.74)) * 0.68
        let innerHaloOpacity = easeSettle(window(clamped, start: 0.45, end: 0.98)) * 0.26

        let dustProgress = easeOutExpo(window(clamped, start: 0.26, end: 1.34))
        let stardust = stardustSeeds.enumerated().map { idx, seed in
            let local = clamp01(dustProgress * 1.15 - Double(idx) * 0.03)
            let radius = lerp(seed.radius0, seed.radius1, local)
            let angle = seed.angle0 + lerp(-0.55, 0.0, local)
            let twinkle = 0.45 + 0.55 * (0.5 + 0.5 * sin(clamped * 5.0 + Double(idx)))
            return LaunchSplashStardustState(
                x: cos(angle) * radius,
                y: sin(angle) * radius,
                scale: lerp(0.3, 0.85, local),
                dotRadius: seed.dotRadius,
                isStar: seed.isStar,
                opacity: local * 0.72 * twinkle
            )
        }

        let waveUp = easeSettle(window(clamped, start: 0.44, end: 0.82))
        let waveCalm = lerp(1.0, 0.14, easeSymmetric(window(clamped, start: 0.78, end: 1.56)))
        let waveExitFade = 1 - easeOutExpo(window(clamped, start: peakDuration - 0.04, end: peakDuration + 0.34))
        let waveAmpScale = waveUp * waveCalm * waveExitFade

        let wordIn = easeSymmetric(window(clamped, start: 0.56, end: 1.28))
        let wordOut = easeSymmetric(window(clamped, start: peakDuration, end: peakDuration + 0.48))
        let wordmarkOpacity = wordIn * (1 - wordOut)
        let wordBlurIn = lerp(4.2, 0.0, easeOutExpo(window(clamped, start: 0.56, end: 1.28)))
        let wordBlurOut = lerp(0.0, 3.6, wordOut)

        let divIn = easeOutExpo(window(clamped, start: 0.64, end: 1.24))
        let divOut = easeSymmetric(window(clamped, start: peakDuration + 0.04, end: peakDuration + 0.46))
        let divVis = 1 - divOut

        let copyIn = easeSymmetric(window(clamped, start: 0.78, end: 1.34))
        let subIn = easeSymmetric(window(clamped, start: 0.92, end: 1.46))

        return LaunchSplashFrame(
            starScale: starScale,
            starRotationDegrees: starRotation,
            starOpacity: starOpacity,
            glowScale: glowScale,
            glowOpacity: glowOpacity,
            maskRadiusRatio: maskRatio,
            emblemScale: emblemScale,
            rimOpacity: rimOpacity,
            rimSweepDegrees: rimSweepDegrees,
            rimSweepOpacity: rimSweepOpacity,
            outerArcDegrees: outerArcDegrees,
            outerArcOpacity: outerArcOpacity,
            innerArcDegrees: innerArcDegrees,
            innerArcOpacity: innerArcOpacity,
            innerHaloOpacity: innerHaloOpacity,
            stardust: stardust,
            wavePrimaryAmplitude: 7.5 * waveAmpScale,
            waveSecondaryAmplitude: 4.2 * waveAmpScale,
            wavePrimaryPhase: -clamped * 9.5,
            waveSecondaryPhase: -clamped * 7.0 + 1.2,
            wavePrimaryOpacity: waveUp * 0.85 * waveExitFade,
            waveSecondaryOpacity: waveUp * 0.34 * waveExitFade,
            waveGlowOpacity: waveUp * waveCalm * 0.35 * waveExitFade,
            wordmarkOpacity: wordmarkOpacity,
            wordmarkBlur: wordBlurIn + wordBlurOut,
            dividerProgress: divIn,
            dividerOpacity: divIn * 0.72 * divVis,
            dividerStarScale: lerp(0.25, 1.0, divIn),
            dividerStarDegrees: lerp(-45, 0, divIn),
            dividerStarOpacity: divIn * divVis,
            copyrightOpacity: copyIn * divVis,
            sublineOpacity: subIn * 0.76 * divVis,
            overlayOpacity: 1 - exitProgress,
            overlayBlur: lerp(0, 4.0, exitProgress),
            isFinished: clamped >= totalDuration
        )
    }

    static func wavePath(
        centerX: Double,
        centerY: Double,
        halfWidth: Double,
        amplitude: Double,
        frequency: Double,
        phase: Double,
        envelopePower: Double
    ) -> Path {
        let steps = 48
        var path = Path()
        for index in 0...steps {
            let norm = (Double(index) / Double(steps)) * 2.0 - 1.0
            let envelope = pow(max(0, 1.0 - norm * norm), envelopePower)
            let x = centerX + norm * halfWidth
            let y = centerY + sin(norm * Double.pi * frequency + phase) * amplitude * envelope
            let point = CGPoint(x: x, y: y)
            if index == 0 {
                path.move(to: point)
            } else {
                path.addLine(to: point)
            }
        }
        return path
    }

    private static func clamp01(_ value: Double) -> Double {
        min(max(0, value), 1)
    }

    private static func window(_ elapsed: TimeInterval, start: TimeInterval, end: TimeInterval) -> Double {
        guard end > start else { return elapsed >= end ? 1 : 0 }
        return clamp01((elapsed - start) / (end - start))
    }

    private static func lerp(_ start: Double, _ end: Double, _ progress: Double) -> Double {
        start + (end - start) * progress
    }

    private static func easeOutExpo(_ t: Double) -> Double {
        cubicBezier(t, p1x: 0.16, p1y: 1.0, p2x: 0.30, p2y: 1.0)
    }

    private static func easeSettle(_ t: Double) -> Double {
        cubicBezier(t, p1x: 0.22, p1y: 1.0, p2x: 0.36, p2y: 1.0)
    }

    private static func easeSymmetric(_ t: Double) -> Double {
        cubicBezier(t, p1x: 0.40, p1y: 0.0, p2x: 0.20, p2y: 1.0)
    }

    private static func easeSpring(_ t: Double) -> Double {
        cubicBezier(t, p1x: 0.32, p1y: 1.38, p2x: 0.58, p2y: 1.0)
    }

    private static func cubicBezier(_ t: Double, p1x: Double, p1y: Double, p2x: Double, p2y: Double) -> Double {
        if t <= 0 { return 0 }
        if t >= 1 { return 1 }
        let cx = 3 * p1x
        let bx = 3 * (p2x - p1x) - cx
        let ax = 1 - cx - bx
        let cy = 3 * p1y
        let by = 3 * (p2y - p1y) - cy
        let ay = 1 - cy - by
        var u = t
        for _ in 0..<6 {
            let x = ((ax * u + bx) * u + cx) * u - t
            let dx = (3 * ax * u + 2 * bx) * u + cx
            if abs(dx) < 1e-6 { break }
            u -= x / dx
            u = min(max(0, u), 1)
        }
        return ((ay * u + by) * u + cy) * u
    }
}
