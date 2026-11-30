import SwiftUI

/// 统一根页面与模态播放器的整卡转场，内部画布不随卡片尺寸缩放。
/// 模态使用实测来源矩形，底板、内容和阴影共用透明度。
struct PlayerCardTransitionHost: View, Animatable {
    @Environment(PlayerPresentationCoordinator.self) private var coordinator
    @Environment(\.colorScheme) private var colorScheme
    var cardProgress: CGFloat
    var horizontalProgress: CGFloat

    // 对实际帧进度求透明度与几何，避免分别插值目标值导致封面提前显现。
    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(cardProgress, horizontalProgress) }
        set {
            cardProgress = newValue.first
            horizontalProgress = newValue.second
        }
    }
    var onChildPresentationChange: ((Bool) -> Void)? = nil
    var sourceFrameProvider: (() -> PlayerTransitionGeometry.Source)? = nil
    var onReady: (() -> Void)? = nil
    var onUnavailableSource: (() -> Void)? = nil
    @State private var canvasWindowFrame: CGRect?

    var body: some View {
        GeometryReader { geo in
            let screenW = geo.size.width
            let p = cardProgress
            let source = sourceFrameProvider?() ?? .root
            let visibility = PlayerTransitionVisibility(cardProgress: p, horizontalProgress: horizontalProgress)

            ZStack {
                // 遮罩覆盖卡片外区域，不能跟随卡片裁切或水平位移。
                Rectangle()
                    .fill(cardBackgroundColor)
                    .opacity(visibility.backdropOpacity)
                    .ignoresSafeArea()
                    .zIndex(100)

                if let geometry = PlayerTransitionGeometry(canvasSize: geo.size,
                                                            canvasWindowFrame: canvasWindowFrame,
                                                            source: source, progress: p) {
                    PlayerTransitionCard(geometry: geometry, cardProgress: p,
                                         horizontalProgress: horizontalProgress, canvasWidth: screenW,
                                         background: cardBackgroundColor) {
                        FullScreenPlayerView(topSafeArea: 0, bottomSafeArea: 0,
                                             verticalDismissDistance: geometry.verticalTravelDistance,
                                             onChildPresentationChange: onChildPresentationChange)
                            // 已开始的下拉不能因逐渐透明而被中途撤销。
                            .allowsHitTesting(coordinator.playerHitTestingEnabled)
                            .accessibilityHidden(!(coordinator.phase == .expanded
                                                      || coordinator.phase == .lyricsFullscreen))
                    }
                    .zIndex(100)

                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // 子节点直接采用当前插值帧，不能再对 frame/opacity 启动第二轮动画。
            .transaction { transaction in
                if coordinator.phase == .expanding
                    || coordinator.phase == .dismissingVertical
                    || coordinator.phase == .dismissingHorizontal
                    || coordinator.isBouncing
                    || cardProgress != coordinator.cardProgress
                    || horizontalProgress != coordinator.horizontalProgress {
                    transaction.animation = nil
                }
            }
            .background {
                if sourceFrameProvider != nil {
                    PlayerTransitionCanvasObserver(onFrame: { canvasWindowFrame = $0 },
                                                   onReady: {
                        guard PlayerTransitionGeometry(canvasSize: geo.size, canvasWindowFrame: canvasWindowFrame,
                                                       source: sourceFrameProvider?() ?? .root, progress: 0) != nil else {
                            onUnavailableSource?()
                            return
                        }
                        onReady?()
                    })
                }
            }
        }
        // 忽略键盘安全区以保持画布尺寸和底边稳定，键盘可覆盖卡片。
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .modifier(AppearanceChangeTransactionModifier())
    }

    private var cardBackgroundColor: Color {
        colorScheme == .dark ? Color(red: 0.16, green: 0.16, blue: 0.17) : NeiroTheme.surface
    }

    // MARK: - 数学辅助

    static func lerp(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat {
        a + (b - a) * t
    }

    static func smoothstep(_ edge0: CGFloat, _ edge1: CGFloat, _ x: CGFloat) -> CGFloat {
        guard edge1 > edge0 else { return x >= edge1 ? 1 : 0 }
        let t = max(0, min(1, (x - edge0) / (edge1 - edge0)))
        return t * t * (3 - 2 * t)
    }
}

/// 纵向渐隐与迷你条交接曲线。
@MainActor
struct PlayerTransitionVisibility {
    let cardOpacity: CGFloat
    let backdropOpacity: CGFloat
    let miniOpacity: CGFloat

    init(cardProgress: CGFloat, horizontalProgress: CGFloat,
         mode: PlayerTransitionGeometry.Mode = .anchored) {
        let p = min(1, max(0, cardProgress))
        let horizontal = PlayerCardTransitionHost.smoothstep(0, 0.32, horizontalProgress)
        backdropOpacity = p * (1 - horizontal)
        // 卡片透明度映射：p ∈ [0.12, 0.65] 平滑淡隐。
        let smoothCardAlpha = PlayerCardTransitionHost.smoothstep(0.12, 0.65, p)
        cardOpacity = (mode == .anchored ? smoothCardAlpha : p) * (1 - horizontal)
        // Mini 播放器在全屏卡片接近底部时平滑淡入交接。
        miniOpacity = 1 - PlayerCardTransitionHost.smoothstep(0.10, 0.40, p)
    }
}

/// 全屏播放器转场卡片：尺寸固定不压缩，随 Y 轴位移与淡入淡出整体运动。
struct PlayerTransitionCard<Content: View>: View {
    let geometry: PlayerTransitionGeometry
    let cardProgress: CGFloat
    let horizontalProgress: CGFloat
    let canvasWidth: CGFloat
    let background: Color
    @ViewBuilder let content: Content

    var body: some View {
        let cornerRadius: CGFloat = 20
        let visibility = PlayerTransitionVisibility(cardProgress: cardProgress,
                                                    horizontalProgress: horizontalProgress,
                                                    mode: geometry.mode)
        ZStack(alignment: .top) {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).fill(background)
            content.frame(width: geometry.fullSize.width, height: geometry.fullSize.height, alignment: .top)
        }
        .frame(width: geometry.cardFrame.width, height: geometry.cardFrame.height)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .compositingGroup()
        .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
        .position(x: geometry.cardFrame.midX, y: geometry.cardFrame.midY)
        .offset(x: geometry.mode == .anchored ? horizontalProgress * canvasWidth : 0)
        .opacity(visibility.cardOpacity)
    }
}

/// 根页面与模态播放条按同一帧进度淡出，避免目标透明度被独立插值。
struct MiniPlayerTransitionOpacity: ViewModifier, Animatable {
    @Environment(PlayerPresentationCoordinator.self) private var coordinator
    var cardProgress: CGFloat
    var horizontalProgress: CGFloat

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(cardProgress, horizontalProgress) }
        set {
            cardProgress = newValue.first
            horizontalProgress = newValue.second
        }
    }

    func body(content: Content) -> some View {
        content
            .opacity(coordinator.miniPlayerOpacity(cardProgress: cardProgress,
                                                   horizontalProgress: horizontalProgress))
            .transaction { $0.animation = nil }
    }
}
