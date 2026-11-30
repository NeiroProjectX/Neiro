import SwiftUI
import UIKit
import PhotosUI

// MARK: - 自定义伪装封面存储管理

enum DisguiseCoverStore {
    static var coverURL: URL? {
        guard let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        let folder = dir.appendingPathComponent("NeiroDisguise", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent("custom_disguise_cover.jpg")
    }

    static func loadCustomCover() -> UIImage? {
        guard let url = coverURL, FileManager.default.fileExists(atPath: url.path) else { return nil }
        return UIImage(contentsOfFile: url.path)
    }

    static func saveCustomCover(_ image: UIImage) {
        guard let url = coverURL, let data = image.jpegData(compressionQuality: 0.9) else { return }
        try? data.write(to: url, options: .atomic)
    }

    static func clearCustomCover() {
        guard let url = coverURL else { return }
        try? FileManager.default.removeItem(at: url)
    }
}

// MARK: - 锁屏绅士伪装子设置界面

/// 锁屏与灵动岛绅士伪装子设置：支持开启/关闭、自定义曲名/作者/专辑，以及自定义上传与裁切封面。
struct DisguisePreferencesView: View {
    @Environment(\.dismiss) private var dismiss
    private let player = AudioPlayerService.shared

    @AppStorage(AudioPlayerService.lockScreenDisguiseStorageKey)
    private var isDisguiseEnabled = false

    @AppStorage("neiro.privacy.disguiseTitle")
    private var customTitle = "音频播放"

    @AppStorage("neiro.privacy.disguiseArtist")
    private var customArtist = "Neiro"

    @AppStorage("neiro.privacy.disguiseAlbum")
    private var customAlbum = ""

    @State private var coverImage: UIImage?
    @State private var selectedPhotoItem: PhotosPickerItem?
    /// 待裁切的候选图，由模态弹窗持有并传递。
    @State private var cropCandidate: DisguiseCropCandidate?

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Color.clear.frame(height: TransparentHeaderStyle.secondary.slotHeight)
                Color.clear.frame(height: 8)

                // 1. 锁屏效果拟真预览卡片
                lockScreenPreviewCard

                // 2. 总开关
                toggleSection

                // 3. 自定义信息表单
                if isDisguiseEnabled {
                    metadataFormSection
                    coverPickerSection
                }
            }
            .padding(.horizontal, 20)
            .miniPlayerContentPadding()
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize)
        .transparentHeader(.secondary, NeiroLocalization.string("锁屏伪装")) { dismiss() }
        .background(NeiroTheme.background, ignoresSafeAreaEdges: .bottom)
        .task {
            coverImage = DisguiseCoverStore.loadCustomCover()
        }
        .onChange(of: isDisguiseEnabled) { _, enabled in
            player.setLockScreenDisguised(enabled)
        }
        .sheet(item: $cropCandidate) { candidate in
            DisguiseCropSheet(image: candidate.image) { cropped in
                DisguiseCoverStore.saveCustomCover(cropped)
                coverImage = cropped
                player.triggerDisguiseRefresh()
                cropCandidate = nil
            } onCancel: {
                cropCandidate = nil
            }
        }
        .onChange(of: selectedPhotoItem) { _, item in
            guard let item else { return }
            Task { await handlePickedPhoto(item) }
        }
    }

    /// 解码选中的照片并交给裁切弹层；结束后清空选择项以支持重复选同一张。
    @MainActor
    private func handlePickedPhoto(_ item: PhotosPickerItem) async {
        defer {
            // 不清空的话，再次点击同一张照片不会产生 onChange，用户会以为"点了没反应"。
            if selectedPhotoItem == item { selectedPhotoItem = nil }
        }
        guard let data = try? await item.loadTransferable(type: Data.self),
              let image = UIImage(data: data) else { return }
        cropCandidate = DisguiseCropCandidate(image: image)
    }

    // MARK: - 拟真锁屏播放卡片预览

    private var lockScreenPreviewCard: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                // 封面预览
                Group {
                    if let coverImage {
                        Image(uiImage: coverImage)
                            .resizable()
                            .scaledToFill()
                    } else {
                        Image(uiImage: AudioPlayerService.disguisedLockScreenArtwork)
                            .resizable()
                            .scaledToFill()
                    }
                }
                .frame(width: 52, height: 52)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(NeiroTheme.hairline, lineWidth: 0.5)
                )

                VStack(alignment: .leading, spacing: 3) {
                    Text(customTitle.isEmpty ? NeiroLocalization.string("音频播放") : customTitle)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(NeiroTheme.textPrimary)
                        .lineLimit(1)

                    Text(customArtist.isEmpty ? "Neiro" : customArtist)
                        .font(.system(size: 12, weight: .regular))
                        .foregroundStyle(NeiroTheme.textSecondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 0)
            }

            // 模拟进度条
            VStack(spacing: 4) {
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(NeiroTheme.hairline)
                    .frame(height: 3)
                    .overlay(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                            .fill(NeiroTheme.accentCrimson)
                            .frame(width: 80, height: 3)
                    }

                HStack {
                    Text("01:24").font(.system(size: 10, design: .monospaced))
                    Spacer()
                    Text("-03:15").font(.system(size: 10, design: .monospaced))
                }
                .foregroundStyle(NeiroTheme.textTertiary)
            }
        }
        .padding(14)
        .background(NeiroTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(NeiroTheme.hairline, lineWidth: 0.5)
        )
    }

    // MARK: - 开关区块

    private var toggleSection: some View {
        HStack(spacing: 12) {
            Text(NeiroLocalization.string("开启锁屏伪装"))
                .font(.body.weight(.semibold))
                .foregroundStyle(NeiroTheme.textPrimary)
            Spacer()
            Toggle("", isOn: $isDisguiseEnabled)
                .labelsHidden()
                .tint(NeiroTheme.accentCrimson)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .neiroCardSurface(cornerRadius: 12)
    }

    // MARK: - 自定义文本区块

    private var metadataFormSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(NeiroLocalization.string("显示文本"))
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(NeiroTheme.textSecondary)
                .padding(.horizontal, 4)

            VStack(spacing: 0) {
                formInputField(titleKey: "歌曲名称", placeholderKey: "例如：音频播放", text: $customTitle)
                Divider().padding(.leading, 14)
                formInputField(titleKey: "艺术家", placeholderKey: "例如：Neiro", text: $customArtist)
                Divider().padding(.leading, 14)
                formInputField(titleKey: "专辑名称", placeholderKey: "可留空", text: $customAlbum)
            }
            .neiroCardSurface(cornerRadius: 12)
        }
    }

    private func formInputField(titleKey: String, placeholderKey: String, text: Binding<String>) -> some View {
        HStack(spacing: 12) {
            Text(NeiroLocalization.string(titleKey))
                .font(.subheadline.weight(.medium))
                .foregroundStyle(NeiroTheme.textPrimary)
                .frame(width: 72, alignment: .leading)

            TextField(NeiroLocalization.string(placeholderKey), text: text)
                .font(.subheadline)
                .foregroundStyle(NeiroTheme.textPrimary)
                .onChange(of: text.wrappedValue) { _, _ in
                    player.triggerDisguiseRefresh()
                }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(minHeight: 44)
    }

    // MARK: - 封面选取与重置

    private var coverPickerSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(NeiroLocalization.string("伪装封面"))
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(NeiroTheme.textSecondary)
                .padding(.horizontal, 4)

            HStack(spacing: 12) {
                Group {
                    if let coverImage {
                        Image(uiImage: coverImage)
                            .resizable()
                            .scaledToFill()
                    } else {
                        Image(uiImage: AudioPlayerService.disguisedLockScreenArtwork)
                            .resizable()
                            .scaledToFill()
                    }
                }
                .frame(width: 48, height: 48)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(NeiroTheme.hairline, lineWidth: 0.5)
                )

                Text(coverImage != nil
                     ? NeiroLocalization.string("自定义封面")
                     : NeiroLocalization.string("默认封面"))
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(NeiroTheme.textPrimary)
                    .lineLimit(1)

                Spacer(minLength: 8)

                HStack(spacing: 8) {
                    if coverImage != nil {
                        Button {
                            DisguiseCoverStore.clearCustomCover()
                            coverImage = nil
                            player.triggerDisguiseRefresh()
                        } label: {
                            Text(NeiroLocalization.string("恢复默认"))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(NeiroTheme.textSecondary)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(NeiroTheme.controlFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .fixedSize()
                        }
                        .buttonStyle(.plain)

                        PhotosPicker(selection: $selectedPhotoItem, matching: .images) {
                            Text(NeiroLocalization.string("更换"))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Color.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(NeiroTheme.accentCrimson, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .fixedSize()
                        }
                        .buttonStyle(.plain)
                    } else {
                        PhotosPicker(selection: $selectedPhotoItem, matching: .images) {
                            Text(NeiroLocalization.string("选择照片"))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Color.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(NeiroTheme.accentCrimson, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .fixedSize()
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(14)
            .neiroCardSurface(cornerRadius: 12)
        }
    }
}

// MARK: - 1:1 正方形裁剪弹层

/// 待裁切候选图。`.sheet(item:)` 要求 `Identifiable`；用图片自身身份做 id，
/// 换图即换弹层内容，避免"旧图残留"。
struct DisguiseCropCandidate: Identifiable {
    let id: ObjectIdentifier
    let image: UIImage

    init(image: UIImage) {
        self.id = ObjectIdentifier(image)
        self.image = image
    }
}

/// 1:1 正方形图片裁剪弹窗，支持缩放、拖拽与边界对齐。
private struct DisguiseCropSheet: View {
    let image: UIImage
    let onCrop: @MainActor (UIImage) -> Void
    let onCancel: @MainActor () -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var pinchScale: CGFloat = 1.0
    @State private var normalizedOffset: CGSize = .zero
    @State private var dragStartOffset: CGSize = .zero
    @State private var pinchStartScale: CGFloat = 1.0
    @State private var exportError: String?
    @State private var selectedDetent: PresentationDetent = .height(430)

    var body: some View {
        NavigationStack {
            GeometryReader { geometry in
                // 与头像裁切同一套尺寸策略：固定紧凑预览、大字体/横屏时可整体滚动。
                let side = AvatarCropGeometry.previewDiameter(
                    in: CGSize(width: max(0, geometry.size.width - 40), height: 300)
                )
                ScrollView {
                    VStack(spacing: 12) {
                        cropPreview(side: side)
                            .frame(maxWidth: .infinity)
                        cropControls
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 8)
                }
            }
            .background(NeiroTheme.background, ignoresSafeAreaEdges: .bottom)
            .navigationTitle(NeiroLocalization.string("裁剪伪装封面"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(NeiroLocalization.string("取消")) {
                        onCancel()
                        dismiss()
                    }
                    .buttonStyle(NeiroTextActionStyle())
                }
                .neiroToolbarActionBackground()
                ToolbarItem(placement: .confirmationAction) {
                    Button(NeiroLocalization.string("完成")) {
                        if let cropped = exportCropped() {
                            onCrop(cropped)
                            dismiss()
                        } else {
                            exportError = NeiroLocalization.string("裁剪失败，请重试")
                        }
                    }
                    .buttonStyle(NeiroTextActionStyle())
                }
                .neiroToolbarActionBackground()
            }
        }
        .neiroSheetSurface()
        .presentationDetents([.height(430), .large], selection: $selectedDetent)
        .presentationCornerRadius(NeiroLayout.sheetCornerRadius)
        .presentationDragIndicator(.visible)
    }

    /// 1:1 预览：方形裁切框 + 可拖拽/双指缩放的底图，位移被钳制在无留白范围内。
    private func cropPreview(side: CGFloat) -> some View {
        ZStack {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: side, height: side)
                .scaleEffect(pinchScale)
                .offset(x: normalizedOffset.width * side,
                        y: normalizedOffset.height * side)
                .frame(width: side, height: side)
                .clipped()

            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.white, lineWidth: 1.5)
                .allowsHitTesting(false)
        }
        .frame(width: side, height: side)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .shadow(color: Color.black.opacity(0.35), radius: 12, y: 6)
        .gesture(
            DragGesture()
                .onChanged { value in
                    guard side > 0 else { return }
                    let raw = CGSize(
                        width: dragStartOffset.width + value.translation.width / side,
                        height: dragStartOffset.height + value.translation.height / side
                    )
                    normalizedOffset = AvatarCropGeometry.clampedOffset(
                        raw, imageSize: image.size, zoom: pinchScale)
                }
                .onEnded { _ in
                    dragStartOffset = normalizedOffset
                }
        )
        .simultaneousGesture(
            MagnifyGesture()
                .onChanged { value in
                    pinchScale = max(1, min(6, pinchStartScale * value.magnification))
                    normalizedOffset = AvatarCropGeometry.clampedOffset(
                        normalizedOffset, imageSize: image.size, zoom: pinchScale)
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
            Text((exportError ?? NeiroLocalization.string("拖动调整位置，双指缩放")).neiroLocalized)
                .font(.footnote)
                .foregroundStyle(exportError == nil ? NeiroTheme.textSecondary : NeiroTheme.dangerText)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
        }
    }

    /// 按预览坐标导出裁切区域：与 `AvatarCropGeometry.cropRect` 同源，天然无边距留白。
    private func exportCropped() -> UIImage? {
        let imageSize = image.size
        guard let cropRect = AvatarCropGeometry.cropRect(
            imageSize: imageSize, zoom: pinchScale, normalizedOffset: normalizedOffset
        ) else { return nil }

        let imageScale = image.scale > 0 ? image.scale : 1
        let outputEdge = max(1, min(cropRect.width * imageScale, 1024))

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1

        let drawScale = outputEdge / cropRect.width
        let drawRect = CGRect(
            x: -cropRect.origin.x * drawScale,
            y: -cropRect.origin.y * drawScale,
            width: imageSize.width * drawScale,
            height: imageSize.height * drawScale
        )

        let renderer = UIGraphicsImageRenderer(
            size: CGSize(width: outputEdge, height: outputEdge), format: format
        )
        return renderer.image { _ in
            image.draw(in: drawRect)
        }
    }
}
