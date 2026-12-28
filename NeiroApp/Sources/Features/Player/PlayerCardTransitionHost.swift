import SwiftUI

/// 统一根页面与模态播放器的整卡转场，内部画布不随卡片尺寸缩放。
/// 将每帧 Animatable 插值与 FullScreenPlayerView 子树构造解耦，避免收起动画逐帧重建整棵播放树。
struct PlayerCardTransitionHost: View {
    @Environment(PlayerPresentationCoordinator.self) private var coordinator
    @Environment(\.colorScheme) private var colorScheme
    var cardProgress: CGFloat
    var horizontalProgress: CGFloat

    var onChildPresentationChange: ((Bool) -> Void)? = nil
    var sourceFrameProvider: (() -> PlayerTransitionGeometry.Source)? = nil
    var onReady: (() -> Void)? = nil
    var onUnavailableSource: (() -> Void)? = nil
    @State private var canvasWindowFrame: CGRect?
    @State private var jewelPalette: JewelFlowPalette?

    var body: some View {
        GeometryReader { geo in
            let source = sourceFrameProvider?() ?? .root
            let baseGeometry = PlayerTransitionGeometry(canvasSize: geo.size,
                                                        canvasWindowFrame: canvasWindowFrame,
                                                        source: source, progress: 1)

            PlayerCardTransitionViewport(
                cardProgress: cardProgress,
                horizontalProgress: horizontalProgress,
                canvasSize: geo.size,
                canvasWindowFrame: canvasWindowFrame,
                source: source,
                cardBackgroundColor: cardBackgroundColor,
                outerBackdropTop: outerBackdropTop,
                outerBackdropBottom: outerBackdropBottom,
                cardBorderColor: cardBorderColor,
                cardShadowColor: cardShadowColor,
                cardShadowRadius: cardShadowRadius,
                cardShadowY: cardShadowY,
                disableChildAnimations: coordinator.phase == .expanding
                    || coordinator.phase == .dismissingVertical
                    || coordinator.phase == .dismissingHorizontal
                    || coordinator.isBouncing
            ) {
                FullScreenPlayerView(topSafeArea: 0, bottomSafeArea: 0,
                                     verticalDismissDistance: baseGeometry?.verticalTravelDistance ?? geo.size.height,
                                     onChildPresentationChange: onChildPresentationChange,
                                     onJewelPaletteChange: { nextPalette in
                                         if jewelPalette != nextPalette {
                                             jewelPalette = nextPalette
                                         }
                                     })
                    // 已开始的下拉不能因逐渐透明而被中途撤销。
                    .allowsHitTesting(coordinator.playerHitTestingEnabled)
                    .accessibilityHidden(!(coordinator.phase == .expanded
                                              || coordinator.phase == .lyricsFullscreen))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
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

    private var effectiveJewelPalette: JewelFlowPalette {
        jewelPalette ?? .fallback
    }

    private var cardBackgroundColor: Color {
        Color(effectiveJewelPalette.baseBottom)
    }

    private var outerBackdropTop: Color {
        colorScheme == .dark
            ? Color(effectiveJewelPalette.darkOuter)
            : Color(effectiveJewelPalette.lightOuterTop)
    }

    private var outerBackdropBottom: Color {
        colorScheme == .dark
            ? Color(effectiveJewelPalette.darkOuter)
            : Color(effectiveJewelPalette.lightOuterBottom)
    }

    private var cardBorderColor: Color {
        colorScheme == .dark ? Color.white.opacity(0.14) : Color.white.opacity(0.42)
    }

    private var cardShadowColor: Color {
        colorScheme == .dark
            ? Color.black.opacity(0.65)
            : Color(effectiveJewelPalette.artworkGlow).opacity(0.28)
    }

    private var cardShadowRadius: CGFloat {
        colorScheme == .dark ? 18 : 16
    }

    private var cardShadowY: CGFloat {
        colorScheme == .dark ? 6 : 6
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

/// 仅对已构建完成的播放器画布逐帧插值位置与透明度，不重新求值内部视图树。
private struct PlayerCardTransitionViewport<Content: View>: View, Animatable {
    var cardProgress: CGFloat
    var horizontalProgress: CGFloat
    let canvasSize: CGSize
    let canvasWindowFrame: CGRect?
    let source: PlayerTransitionGeometry.Source
    let cardBackgroundColor: Color
    let outerBackdropTop: Color
    let outerBackdropBottom: Color
    let cardBorderColor: Color
    let cardShadowColor: Color
    let cardShadowRadius: CGFloat
    let cardShadowY: CGFloat
    let disableChildAnimations: Bool
    let content: Content

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(cardProgress, horizontalProgress) }
        set {
            cardProgress = newValue.first
            horizontalProgress = newValue.second
        }
    }

    init(
        cardProgress: CGFloat,
        horizontalProgress: CGFloat,
        canvasSize: CGSize,
        canvasWindowFrame: CGRect?,
        source: PlayerTransitionGeometry.Source,
        cardBackgroundColor: Color,
        outerBackdropTop: Color,
        outerBackdropBottom: Color,
        cardBorderColor: Color,
        cardShadowColor: Color,
        cardShadowRadius: CGFloat,
        cardShadowY: CGFloat,
        disableChildAnimations: Bool,
        @ViewBuilder content: () -> Content
    ) {
        self.cardProgress = cardProgress
        self.horizontalProgress = horizontalProgress
        self.canvasSize = canvasSize
        self.canvasWindowFrame = canvasWindowFrame
        self.source = source
        self.cardBackgroundColor = cardBackgroundColor
        self.outerBackdropTop = outerBackdropTop
        self.outerBackdropBottom = outerBackdropBottom
        self.cardBorderColor = cardBorderColor
        self.cardShadowColor = cardShadowColor
        self.cardShadowRadius = cardShadowRadius
        self.cardShadowY = cardShadowY
        self.disableChildAnimations = disableChildAnimations
        self.content = content()
    }

    var body: some View {
        let p = cardProgress
        let visibility = PlayerTransitionVisibility(cardProgress: p, horizontalProgress: horizontalProgress)

        ZStack {
            // 遮罩覆盖卡片外区域，不能跟随卡片裁切或水平位移。
            LinearGradient(
                colors: [outerBackdropTop, outerBackdropBottom],
                startPoint: .top,
                endPoint: .bottom
            )
            .opacity(visibility.backdropOpacity)
            .ignoresSafeArea()
            .zIndex(100)

            if let geometry = PlayerTransitionGeometry(canvasSize: canvasSize,
                                                        canvasWindowFrame: canvasWindowFrame,
                                                        source: source, progress: p) {
                PlayerTransitionCard(geometry: geometry, cardProgress: p,
                                     horizontalProgress: horizontalProgress, canvasWidth: canvasSize.width,
                                     background: cardBackgroundColor,
                                     borderColor: cardBorderColor,
                                     shadowColor: cardShadowColor,
                                     shadowRadius: cardShadowRadius,
                                     shadowY: cardShadowY) {
                    content
                }
                .zIndex(100)
            }
        }
        // 子节点直接采用当前插值帧，不能再对 frame/opacity 启动第二轮动画。
        .transaction { transaction in
            if disableChildAnimations {
                transaction.animation = nil
            }
        }
    }
}

/// 纵向、横向退场与迷你条交接曲线。
@MainActor
struct PlayerTransitionVisibility {
    let cardOpacity: CGFloat
    let backdropOpacity: CGFloat
    let miniOpacity: CGFloat

    init(cardProgress: CGFloat, horizontalProgress: CGFloat,
         mode: PlayerTransitionGeometry.Mode = .anchored) {
        let p = min(1, max(0, cardProgress))
        let h = min(1, max(0, horizontalProgress))
        let horizontalBackdrop = PlayerCardTransitionHost.smoothstep(0, 0.65, h)
        let horizontalCard = PlayerCardTransitionHost.smoothstep(0.18, 0.90, h)
        backdropOpacity = p * (1 - horizontalBackdrop)
        // 卡片透明度映射：p ∈ [0.04, 0.48] 延迟渐隐，确保下滑下落轨迹全程清晰可见；
        // 左缘右滑时延迟到 h ∈ [0.18, 0.90] 才淡出，使底板渐隐、Mini 淡入与滑出卡片柔和交接。
        let smoothCardAlpha = PlayerCardTransitionHost.smoothstep(0.04, 0.48, p)
        cardOpacity = mode == .anchored ? smoothCardAlpha * (1 - horizontalCard) : backdropOpacity
        // 下滑临底或左缘右滑退场时均同步柔和淡入 Mini 条，避免退场后空白再突现。
        let verticalMini = 1 - PlayerCardTransitionHost.smoothstep(0.10, 0.40, p)
        let horizontalMini = PlayerCardTransitionHost.smoothstep(0.14, 0.78, h)
        miniOpacity = max(verticalMini, horizontalMini)
    }
}

/// 全屏播放器转场卡片：尺寸固定不压缩，随 Y 轴位移与淡入淡出整体运动。
struct PlayerTransitionCard<Content: View>: View {
    let geometry: PlayerTransitionGeometry
    let cardProgress: CGFloat
    let horizontalProgress: CGFloat
    let canvasWidth: CGFloat
    let background: Color
    var borderColor: Color? = nil
    var shadowColor: Color = .black.opacity(0.12)
    var shadowRadius: CGFloat = 6
    var shadowY: CGFloat = 2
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
        .overlay {
            if let borderColor {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: 0.8)
                    .allowsHitTesting(false)
            }
        }
        .compositingGroup()
        .shadow(color: shadowColor, radius: shadowRadius, y: shadowY)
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
