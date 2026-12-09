import SwiftUI

/// iOS 26+ 使用原生 Liquid Glass；旧系统或旧 SDK 使用普通系统材质。
/// 编译器分支让尚未包含 iOS 26 SDK 的工具链仍可构建兼容路径。
struct NeiroGlassSurfaceModifier<S: Shape>: ViewModifier {
    var shape: S
    /// 原生玻璃启用触控反光；兼容材质区分控件与静态容器的密度。
    var interactive: Bool = true
    /// 浮层卡片叠放高饱和封面时启用稳定底衬，防止背景杂色大片染脏玻璃。
    var stabilizesBackdrop: Bool = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @ViewBuilder
    func body(content: Content) -> some View {
        Group {
            #if compiler(>=6.2)
            if #available(iOS 26.0, *), !reduceTransparency {
                // 浮层开启稳定底衬时在玻璃下方铺垫极克制明度层，避免封面直透污染前景对比度。
                content
                    .background {
                        if stabilizesBackdrop {
                            shape.fill(backdropVeilColor)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
                    .glassEffect(.regular.interactive(interactive), in: shape)
            } else {
                compatibilitySurface(content)
            }
            #else
            compatibilitySurface(content)
            #endif
        }
        .modifier(AppearanceChangeTransactionModifier())
    }

    private func compatibilitySurface(_ content: Content) -> some View {
        content.background {
            surface
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private var surface: some View {
        baseSurface
            .overlay {
                if stabilizesBackdrop && !reduceTransparency {
                    shape.fill(backdropVeilColor)
                }
            }
            .overlay {
                if !reduceTransparency {
                    shape.fill(reflection)
                }
            }
            .overlay {
                shape.stroke(rimLight, lineWidth: contrast == .increased ? 1.2 : 0.85)
            }
            // 阴影只施加给底板，避免文字和图标产生重影。
            .shadow(color: .black.opacity(colorScheme == .dark ? (stabilizesBackdrop ? 0.42 : 0.22) : (stabilizesBackdrop ? 0.16 : 0.10)),
                    radius: stabilizesBackdrop ? 22 : (interactive ? 6 : 12),
                    y: stabilizesBackdrop ? 10 : (interactive ? 2 : 5))
    }

    private var backdropVeilColor: Color {
        NeiroTheme.surface.opacity(colorScheme == .dark ? 0.54 : 0.66)
    }

    @ViewBuilder
    private var baseSurface: some View {
        if reduceTransparency {
            shape.fill(NeiroTheme.surface)
        } else {
            // 只采样一次背景；重复叠加模糊材质会使表面浑浊。
            shape.fill(material)
        }
    }

    private var material: Material {
        if contrast == .increased || stabilizesBackdrop { return .regular }
        return interactive ? .ultraThin : .thin
    }

    private var reflection: LinearGradient {
        LinearGradient(
            colors: [
                .white.opacity(colorScheme == .dark ? (stabilizesBackdrop ? 0.14 : 0.12) : (stabilizesBackdrop ? 0.30 : 0.24)),
                .white.opacity(0.02),
                .white.opacity(colorScheme == .dark ? 0.04 : 0.08)
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    private var rimLight: LinearGradient {
        let increased = contrast == .increased
        return LinearGradient(
            colors: [
                .white.opacity(increased ? 0.85 : (colorScheme == .dark ? 0.38 : 0.72)),
                .white.opacity(increased ? 0.35 : 0.10),
                .black.opacity(increased ? 0.30 : 0.10),
                .white.opacity(increased ? 0.55 : (colorScheme == .dark ? 0.20 : 0.42))
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }
}

extension View {
    /// 统一玻璃材质；原生 Liquid Glass 需要 iOS 26+ 及相应 SDK 构建。
    func neiroGlassSurface<S: Shape>(in shape: S, interactive: Bool = true, stabilizesBackdrop: Bool = false) -> some View {
        modifier(NeiroGlassSurfaceModifier(shape: shape, interactive: interactive, stabilizesBackdrop: stabilizesBackdrop))
    }

    /// 连续圆角矩形便捷重载，默认采用静态容器材质。
    func neiroGlassSurface(cornerRadius: CGFloat, interactive: Bool = false, stabilizesBackdrop: Bool = false) -> some View {
        neiroGlassSurface(
            in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous),
            interactive: interactive,
            stabilizesBackdrop: stabilizesBackdrop
        )
    }
}
