import SwiftUI

/// 将本地头像或默认图标显示为圆形，外观由调用方配置。
struct AvatarView: View {
    let image: UIImage?
    let size: CGFloat

    var strokeWidth: CGFloat = 0
    var strokeColor: Color = NeiroTheme.hairline
    var shadowColor: Color = .black
    var shadowRadius: CGFloat = 0
    var shadowY: CGFloat = 0

    var defaultBackground: Color = NeiroTheme.surface
    var defaultIconColor: Color = NeiroTheme.textSecondary

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    Circle().fill(defaultBackground)
                    Image(systemName: "person.fill")
                        .font(.system(size: size * 0.46))
                        .foregroundStyle(defaultIconColor)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay(Circle().stroke(strokeColor, lineWidth: strokeWidth))
        .shadow(color: shadowColor.opacity(shadowRadius > 0 ? 0.15 : 0),
                radius: shadowRadius, y: shadowY)
    }
}
