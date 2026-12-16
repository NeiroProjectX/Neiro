import SwiftUI

/// 三类数据源头像裁切形态：主站圆形、外源方形圆角、自建圆角正六边形。
enum AvatarShape: Hashable, Sendable {
    case circle
    case roundedSquare(CGFloat)
    case roundedHexagon
}

/// 带微妙圆角的正六边形轮廓，用于自建服务器自定义头像与裁切预览。
struct RoundedHexagonShape: Shape {
    var cornerFraction: CGFloat = 0.12

    func path(in rect: CGRect) -> Path {
        let edge = min(rect.width, rect.height)
        guard edge > 0 else { return Path() }
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let radius = edge * 0.48
        let cornerRadius = edge * cornerFraction

        let vertices: [CGPoint] = (0..<6).map { index in
            let angle = CGFloat(index) * (.pi / 3) - (.pi / 2)
            return CGPoint(
                x: center.x + radius * cos(angle),
                y: center.y + radius * sin(angle)
            )
        }

        var path = Path()
        for index in 0..<6 {
            let current = vertices[index]
            let next = vertices[(index + 1) % 6]
            let prev = vertices[(index + 5) % 6]
            let midBefore = CGPoint(x: (prev.x + current.x) / 2, y: (prev.y + current.y) / 2)
            if index == 0 {
                path.move(to: midBefore)
            }
            path.addArc(tangent1End: current, tangent2End: next, radius: cornerRadius)
        }
        path.closeSubpath()
        return path
    }
}

/// 将本地头像或默认图标显示为圆形、方形圆角或正六边形，外观由调用方配置。
struct AvatarView: View {
    let image: UIImage?
    let size: CGFloat

    var cornerRadius: CGFloat? = nil
    var shapeKind: AvatarShape? = nil
    var defaultSystemImage: String? = nil
    var strokeWidth: CGFloat = 0
    var strokeColor: Color = NeiroTheme.hairline
    var shadowColor: Color = .black
    var shadowRadius: CGFloat = 0
    var shadowY: CGFloat = 0

    var defaultBackground: Color = NeiroTheme.surface
    var defaultIconColor: Color = NeiroTheme.textSecondary

    private var resolvedShape: AvatarShape {
        if let shapeKind { return shapeKind }
        if let cornerRadius { return .roundedSquare(cornerRadius) }
        return .circle
    }

    /// 以六边形为基准校准三种形态的视觉等重尺寸，确保同槽位与邻近图标协调节制。
    static func opticalSize(for shape: AvatarShape, slotSize: CGFloat) -> CGFloat {
        switch shape {
        case .roundedHexagon:
            return slotSize
        case .circle:
            return (slotSize * 0.90).rounded(.toNearestOrAwayFromZero)
        case .roundedSquare:
            return (slotSize * 0.83).rounded(.toNearestOrAwayFromZero)
        }
    }

    private var renderedSize: CGFloat {
        Self.opticalSize(for: resolvedShape, slotSize: size)
    }

    private var shape: AnyShape {
        switch resolvedShape {
        case .circle:
            return AnyShape(Circle())
        case .roundedSquare(let radius):
            let scaledRadius = radius * (renderedSize / max(size, 1))
            return AnyShape(RoundedRectangle(cornerRadius: scaledRadius, style: .continuous))
        case .roundedHexagon:
            return AnyShape(RoundedHexagonShape())
        }
    }

    private var fallbackSystemImage: String {
        if let defaultSystemImage { return defaultSystemImage }
        switch resolvedShape {
        case .circle: return "person.fill"
        case .roundedSquare: return "antenna.radiowaves.left.and.right"
        case .roundedHexagon: return "server.rack"
        }
    }

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    shape.fill(defaultBackground)
                    Image(systemName: fallbackSystemImage)
                        .font(.system(size: renderedSize * 0.46))
                        .foregroundStyle(defaultIconColor)
                }
            }
        }
        .frame(width: renderedSize, height: renderedSize)
        .clipShape(shape)
        .overlay(shape.stroke(strokeColor, lineWidth: strokeWidth))
        .shadow(color: shadowColor.opacity(shadowRadius > 0 ? 0.15 : 0),
                radius: shadowRadius, y: shadowY)
        .frame(width: size, height: size)
    }
}
