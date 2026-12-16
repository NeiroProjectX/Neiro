import SwiftUI
import UIKit

/// 裁切并导出方形账户头像，圆形遮罩用于预览。
/// 平移与缩放限制保证裁切框无留白；按原图方向与坐标计算裁切区域，导出边长不超过 1024 像素。
struct AvatarCropView: View {
    let image: UIImage
    var isRoundedSquare: Bool = false
    var shapeKind: AvatarShape? = nil
    let onCrop: @MainActor (UIImage) -> Void
    let onCancel: @MainActor () -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var pinchScale: CGFloat = 1.0
    /// 按预览直径归一化，窗口尺寸变化时保留相同的原图构图。
    @State private var normalizedOffset: CGSize = .zero
    @State private var dragStartOffset: CGSize = .zero
    @State private var pinchStartScale: CGFloat = 1.0
    @State private var exportError: String?
    @State private var selectedDetent: PresentationDetent = .height(380)

    var body: some View {
        GeometryReader { geometry in
            // 固定紧凑预览上限；横屏或大字体时允许整体滚动，操作按钮不被裁切。
            let diameter = AvatarCropGeometry.previewDiameter(
                in: CGSize(width: max(0, geometry.size.width - 40), height: 220)
            )
            ScrollView {
                VStack(spacing: 12) {
                    cropPreview(diameter: diameter)
                        .frame(maxWidth: .infinity)
                    cropControls
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollIndicators(.hidden)
        }
        .background(NeiroTheme.background, ignoresSafeAreaEdges: .bottom)
        .neiroSheetHeader(title: NeiroLocalization.string("裁剪头像"))
        .neiroSheetSurface()
        .presentationDetents([.height(380), .large], selection: $selectedDetent)
        .presentationDragIndicator(.visible)
    }

    private func cropPreview(diameter: CGFloat) -> some View {
        let resolvedShape = shapeKind ?? (isRoundedSquare ? .roundedSquare(diameter * 0.27) : .circle)
        let maskShape: AnyShape = switch resolvedShape {
        case .circle:
            AnyShape(Circle())
        case .roundedSquare(let radius):
            AnyShape(RoundedRectangle(cornerRadius: radius > 0 ? diameter * 0.27 : diameter * 0.27, style: .continuous))
        case .roundedHexagon:
            AnyShape(RoundedHexagonShape())
        }
        return ZStack {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: diameter, height: diameter)
                .scaleEffect(pinchScale)
                .offset(x: normalizedOffset.width * diameter, y: normalizedOffset.height * diameter)
                .frame(width: diameter, height: diameter)
                .clipped()
                .clipShape(maskShape)

            maskShape
                .stroke(NeiroTheme.hairline, lineWidth: 1)
        }
        .frame(width: diameter, height: diameter)
        .gesture(
            DragGesture()
                .onChanged { value in
                    guard diameter > 0 else { return }
                    let raw = CGSize(
                        width: dragStartOffset.width + value.translation.width / diameter,
                        height: dragStartOffset.height + value.translation.height / diameter
                    )
                    normalizedOffset = AvatarCropGeometry.clampedOffset(raw, imageSize: image.size, zoom: pinchScale)
                }
                .onEnded { _ in
                    dragStartOffset = normalizedOffset
                }
        )
        .simultaneousGesture(
            MagnifyGesture()
                .onChanged { value in
                    pinchScale = max(1, min(6, pinchStartScale * value.magnification))
                    normalizedOffset = AvatarCropGeometry.clampedOffset(normalizedOffset, imageSize: image.size, zoom: pinchScale)
                    dragStartOffset = normalizedOffset
                }
                .onEnded { _ in
                    pinchStartScale = pinchScale
                    dragStartOffset = normalizedOffset
                }
        )
    }

    private var cropControls: some View {
        VStack(spacing: 10) {
            Text((exportError ?? "拖动调整位置，双指缩放").neiroLocalized)
                .font(.footnote)
                .foregroundStyle(exportError == nil ? NeiroTheme.textSecondary : NeiroTheme.dangerText)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
            HStack(spacing: 12) {
                Button {
                    onCancel()
                    dismiss()
                } label: {
                    Text("取消").frame(maxWidth: .infinity)
                }
                .buttonStyle(CompactSecondaryActionStyle())

                Button {
                    if let cropped = exportCropped() {
                        onCrop(cropped)
                        dismiss()
                    } else {
                        exportError = "裁剪失败，请重试"
                    }
                } label: {
                    Text("使用头像").frame(maxWidth: .infinity)
                }
                .buttonStyle(CompactPrimaryActionStyle())
            }
        }
    }


    /// 按预览坐标导出裁切区域，直接绘制目标尺寸以避免分配完整原图位图；UIImage 绘制同时处理图片方向。
    private func exportCropped() -> UIImage? {
        let s = image.size
        guard let cropRect = AvatarCropGeometry.cropRect(
            imageSize: s, zoom: pinchScale, normalizedOffset: normalizedOffset
        ) else { return nil }

        let imgScale = image.scale > 0 ? image.scale : 1
        let outputEdge = max(1, min(cropRect.width * imgScale, 1024))

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1

        let drawScale = outputEdge / cropRect.width
        let drawRect = CGRect(
            x: -cropRect.origin.x * drawScale,
            y: -cropRect.origin.y * drawScale,
            width: s.width * drawScale,
            height: s.height * drawScale
        )

        let renderer = UIGraphicsImageRenderer(
            size: CGSize(width: outputEdge, height: outputEdge), format: format
        )
        return renderer.image { _ in
            image.draw(in: drawRect)
        }
    }
}

/// 预览与导出共用无量纲位移，避免横竖屏切换改变裁剪结果。
enum AvatarCropGeometry {
    static func previewDiameter(in available: CGSize) -> CGFloat {
        guard available.width.isFinite, available.height.isFinite else { return 0 }
        return max(0, min(280, min(available.width, available.height)))
    }

    static func clampedOffset(_ offset: CGSize, imageSize: CGSize, zoom: CGFloat) -> CGSize {
        guard let side = cropSide(imageSize: imageSize, zoom: zoom) else { return .zero }
        let maxX = max(0, (imageSize.width / side - 1) / 2)
        let maxY = max(0, (imageSize.height / side - 1) / 2)
        return CGSize(
            width: min(maxX, max(-maxX, offset.width)),
            height: min(maxY, max(-maxY, offset.height))
        )
    }

    static func cropRect(imageSize: CGSize, zoom: CGFloat, normalizedOffset: CGSize) -> CGRect? {
        guard let side = cropSide(imageSize: imageSize, zoom: zoom),
              normalizedOffset.width.isFinite, normalizedOffset.height.isFinite else { return nil }
        let offset = clampedOffset(normalizedOffset, imageSize: imageSize, zoom: zoom)
        return CGRect(
            x: (imageSize.width - side) / 2 - offset.width * side,
            y: (imageSize.height - side) / 2 - offset.height * side,
            width: side,
            height: side
        )
    }

    private static func cropSide(imageSize: CGSize, zoom: CGFloat) -> CGFloat? {
        guard imageSize.width.isFinite, imageSize.height.isFinite,
              imageSize.width > 0, imageSize.height > 0,
              zoom.isFinite, zoom >= 1 else { return nil }
        return min(imageSize.width, imageSize.height) / zoom
    }
}
