import SwiftUI
import UIKit

// MARK: - 确定性声波纹生成器

enum PosterWaveformGenerator {
    /// 基于 workID 确定性生成声波柱高度列表（单位：pt，范围 5...28）。
    static func barHeights(forWorkID workID: Int, count: Int = 36) -> [CGFloat] {
        guard count > 0 else { return [] }
        var state = UInt64(bitPattern: Int64(workID)) ^ 0x9E3779B97F4A7C15
        func nextRandom() -> Double {
            state = state &+ 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            z = z ^ (z >> 31)
            return Double(z & 0xFFFFFF) / Double(0xFFFFFF)
        }

        return (0..<count).map { i in
            let progress = Double(i) / Double(count - 1)
            // 组合多频率正弦波与随机扰动生成波形高度
            let wave1 = sin(progress * .pi) * 0.65
            let wave2 = sin(progress * .pi * 2.8 + 0.2) * 0.24
            let wave3 = sin(progress * .pi * 5.2) * 0.12
            let jitter = (nextRandom() - 0.5) * 0.26
            let normalized = min(max(wave1 + wave2 + wave3 + jitter + 0.12, 0.12), 1.0)
            return CGFloat(5.0 + normalized * 23.0)
        }
    }
}

// MARK: - 海报风格枚举

enum PosterStyle: String, CaseIterable, Identifiable {
    case dynamicVibrant
    case matteDark
    case cleanLight
    case crimsonTint

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .dynamicVibrant: return NeiroLocalization.string("动态取色")
        case .matteDark: return NeiroLocalization.string("哑光暗黑")
        case .cleanLight: return NeiroLocalization.string("极简浅色")
        case .crimsonTint: return NeiroLocalization.string("品牌绯红")
        }
    }
}

private extension UIColor {
    func darkened(by factor: CGFloat) -> UIColor {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        if getRed(&r, green: &g, blue: &b, alpha: &a) {
            return UIColor(red: max(0, min(1, r * factor)),
                           green: max(0, min(1, g * factor)),
                           blue: max(0, min(1, b * factor)),
                           alpha: a)
        }
        return self
    }
}

// MARK: - 拍立得海报卡片纯渲染视图

struct WorkPolaroidCard: View {
    let work: Work
    let coverImage: UIImage?
    var subtitle: String? = nil
    var style: PosterStyle = .dynamicVibrant
    var dynamicPrimary: UIColor = UIColor(red: 224/255, green: 40/255, blue: 75/255, alpha: 1)
    var dynamicSecondary: UIColor = UIColor(red: 80/255, green: 30/255, blue: 120/255, alpha: 1)

    private static let cardWidth: CGFloat = 368
    private static let cardHeight: CGFloat = 502
    private static let coverWidth: CGFloat = 336
    private static let coverHeight: CGFloat = 252 // 4:3 比例

    private var effectiveSubtitle: String {
        if let subtitle, !subtitle.isEmpty { return subtitle }
        let circle = work.circleTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let vas = (work.vas ?? []).map(\.name).filter { !$0.isEmpty }
        if !circle.isEmpty && !vas.isEmpty {
            return "\(circle) ｜ \(vas.joined(separator: " · "))"
        }
        return circle.isEmpty ? vas.joined(separator: " · ") : circle
    }

    private var waveformBars: [CGFloat] {
        PosterWaveformGenerator.barHeights(forWorkID: work.id, count: 36)
    }

    // MARK: - 样式动态取色映射

    private var canvasBackground: some View {
        Group {
            switch style {
            case .dynamicVibrant:
                LinearGradient(
                    colors: [
                        Color(uiColor: dynamicPrimary.darkened(by: 0.12)),
                        Color(uiColor: dynamicSecondary.darkened(by: 0.08)),
                        Color(red: 14/255, green: 14/255, blue: 18/255)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            case .matteDark:
                Color(red: 16/255, green: 16/255, blue: 19/255)
            case .cleanLight:
                Color(red: 242/255, green: 242/255, blue: 245/255)
            case .crimsonTint:
                LinearGradient(
                    colors: [
                        Color(red: 20/255, green: 8/255, blue: 11/255),
                        Color(red: 12/255, green: 5/255, blue: 7/255)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
        }
    }

    private var cardBackground: some View {
        Group {
            switch style {
            case .dynamicVibrant:
                LinearGradient(
                    colors: [
                        Color(uiColor: dynamicPrimary.darkened(by: 0.24)),
                        Color(uiColor: dynamicSecondary.darkened(by: 0.18))
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            case .matteDark:
                LinearGradient(
                    colors: [
                        Color(red: 27/255, green: 26/255, blue: 30/255),
                        Color(red: 22/255, green: 21/255, blue: 25/255)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            case .cleanLight:
                LinearGradient(
                    colors: [
                        Color(red: 248/255, green: 248/255, blue: 250/255),
                        Color.white
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            case .crimsonTint:
                LinearGradient(
                    colors: [
                        Color(red: 44/255, green: 14/255, blue: 20/255),
                        Color(red: 24/255, green: 9/255, blue: 12/255)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            }
        }
    }

    private var cardBorderColor: Color {
        switch style {
        case .dynamicVibrant:
            return Color.white.opacity(0.12)
        case .matteDark:
            return Color.white.opacity(0.10)
        case .cleanLight:
            return Color.black.opacity(0.08)
        case .crimsonTint:
            return Color(red: 180/255, green: 40/255, blue: 60/255).opacity(0.30)
        }
    }

    private var cardShadowColor: Color {
        switch style {
        case .dynamicVibrant, .matteDark, .crimsonTint:
            return Color.black.opacity(0.45)
        case .cleanLight:
            return Color.black.opacity(0.10)
        }
    }

    private var titleColor: Color {
        switch style {
        case .dynamicVibrant:
            return Color(red: 248/255, green: 246/255, blue: 250/255)
        case .matteDark:
            return Color(red: 245/255, green: 242/255, blue: 247/255)
        case .cleanLight:
            return Color(red: 24/255, green: 24/255, blue: 28/255)
        case .crimsonTint:
            return Color(red: 255/255, green: 240/255, blue: 242/255)
        }
    }

    private var subtitleColor: Color {
        switch style {
        case .dynamicVibrant:
            return Color(red: 216/255, green: 212/255, blue: 224/255)
        case .matteDark:
            return Color(red: 202/255, green: 197/255, blue: 207/255)
        case .cleanLight:
            return Color(red: 92/255, green: 92/255, blue: 100/255)
        case .crimsonTint:
            return Color(red: 223/255, green: 184/255, blue: 191/255)
        }
    }

    private var dividerColor: Color {
        switch style {
        case .dynamicVibrant, .crimsonTint:
            return Color.white.opacity(0.10)
        case .matteDark:
            return Color.white.opacity(0.08)
        case .cleanLight:
            return Color.black.opacity(0.08)
        }
    }

    private var accentWaveColor: Color {
        switch style {
        case .dynamicVibrant:
            return Color(uiColor: dynamicPrimary)
        case .matteDark, .cleanLight:
            return NeiroTheme.accentCrimson
        case .crimsonTint:
            return Color(red: 235/255, green: 50/255, blue: 80/255)
        }
    }

    private var dimWaveColor: Color {
        switch style {
        case .dynamicVibrant:
            return Color.white.opacity(0.24)
        case .matteDark:
            return Color.white.opacity(0.22)
        case .cleanLight:
            return Color.black.opacity(0.18)
        case .crimsonTint:
            return Color.white.opacity(0.20)
        }
    }

    private var brandingTextColor: Color {
        switch style {
        case .dynamicVibrant:
            return Color(red: 248/255, green: 246/255, blue: 250/255)
        case .matteDark:
            return Color(red: 245/255, green: 242/255, blue: 247/255)
        case .cleanLight:
            return Color(red: 24/255, green: 24/255, blue: 28/255)
        case .crimsonTint:
            return Color(red: 255/255, green: 240/255, blue: 242/255)
        }
    }

    var body: some View {
        ZStack {
            canvasBackground

            VStack(alignment: .center, spacing: 0) {
                // 海报固定按封面、编号、标题、作品信息和品牌栏的顺序绘制。
                coverView
                    .padding(.top, 16)
                    .padding(.horizontal, 16)

                HStack(spacing: 6) {
                    Image(systemName: "waveform")
                        .font(.system(size: 10, weight: .bold))
                    Text(work.displayId)
                        .font(.system(size: 13, weight: .bold, design: .monospaced))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(NeiroTheme.accentCrimson)
                )
                .padding(.top, 16)

                Text(work.title)
                    .font(.system(size: 16.5, weight: .bold))
                    .foregroundStyle(titleColor)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .lineSpacing(3.5)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 14)
                    .padding(.horizontal, 18)

                if !effectiveSubtitle.isEmpty {
                    Text(effectiveSubtitle)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(subtitleColor)
                        .multilineTextAlignment(.center)
                        .lineLimit(1)
                        .padding(.top, 10)
                        .padding(.horizontal, 18)
                }

                Spacer(minLength: 12)

                Text("ASMR.ONE")
                    .font(.system(size: 14, weight: .semibold, design: .serif))
                    .tracking(3.0)
                    .foregroundStyle(NeiroTheme.accentCrimson)
                    .padding(.bottom, 10)

                Rectangle()
                    .fill(dividerColor)
                    .frame(height: 0.5)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)

                bottomBrandingBar
                    .padding(.horizontal, 16)
                    .padding(.bottom, 14)
            }
            .frame(width: Self.cardWidth, height: Self.cardHeight)
            .background {
                cardBackground
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(cardBorderColor, lineWidth: 0.5)
            )
            .shadow(color: cardShadowColor, radius: 12, y: 6)
        }
        .frame(width: 400, height: 533.33) // 3:4 比例 (@3x = 1200 x 1600 px)
    }

    private var coverView: some View {
        Group {
            if let coverImage {
                Image(uiImage: coverImage)
                    .resizable()
                    .scaledToFill()
                    .frame(width: Self.coverWidth, height: Self.coverHeight)
                    .clipped()
            } else {
                Rectangle()
                    .fill(Color.white.opacity(0.06))
                    .frame(width: Self.coverWidth, height: Self.coverHeight)
                    .overlay {
                        Image(systemName: "photo")
                            .font(.system(size: 34))
                            .foregroundStyle(Color.white.opacity(0.25))
                    }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(cardBorderColor, lineWidth: 0.5)
        )
        .shadow(color: Color.black.opacity(0.25), radius: 8, y: 4)
    }

    private var bottomBrandingBar: some View {
        HStack(alignment: .center, spacing: 0) {
            // 声波柱列表
            HStack(alignment: .center, spacing: 2.4) {
                ForEach(Array(waveformBars.enumerated()), id: \.offset) { index, h in
                    let isAccent = index < Int(Double(waveformBars.count) * 0.45)
                    RoundedRectangle(cornerRadius: 1.2, style: .continuous)
                        .fill(isAccent ? accentWaveColor : dimWaveColor)
                        .frame(width: 2.4, height: h)
                }
            }
            .frame(height: 30, alignment: .center)

            Spacer()

            // 品牌图标与文本标识
            HStack(spacing: 5) {
                Image("NeiroLogo")
                    .resizable()
                    .scaledToFill()
                    .frame(width: 18, height: 18)
                    .clipShape(RoundedRectangle(cornerRadius: 4.5, style: .continuous))
                Text("Neiro")
                    .font(.system(size: 12, weight: .bold, design: .rounded))
                    .foregroundStyle(brandingTextColor)
            }
        }
    }
}

// MARK: - 分享作品海报导出弹层与面板

struct WorkPolaroidExportSheet: View {
    let work: Work
    var subtitle: String? = nil
    var preloadedImage: UIImage? = nil
    var onShare: ((URL) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(\.asmrAPI) private var api
    @State private var coverImage: UIImage?
    @State private var renderedPoster: UIImage?
    @State private var isRendering = false
    @State private var selectedStyle: PosterStyle = .dynamicVibrant
    @State private var dynamicPrimary: UIColor = UIColor(red: 224/255, green: 40/255, blue: 75/255, alpha: 1)
    @State private var dynamicSecondary: UIColor = UIColor(red: 80/255, green: 30/255, blue: 120/255, alpha: 1)

    var body: some View {
        NavigationStack {
            GeometryReader { geometry in
                let availableHeight = geometry.size.height
                // 根据剩余可用高度动态计算海报预览尺寸（固定组件总高度为 136 pt）。
                let previewBudget = availableHeight - 136
                let previewHeight = max(90, min(300, previewBudget))
                let previewWidth = previewHeight * (3.0 / 4.0)

                VStack(spacing: 0) {
                    ScrollView(showsIndicators: false) {
                        VStack(spacing: 12) {
                            // 海报等比缩放自适应预览
                            posterPreview(width: previewWidth, height: previewHeight)
                                .padding(.top, 6)

                            // 4 种风格圆形色块切换选择器
                            styleSelectorSection
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .scrollBounceBehavior(.basedOnSize)

                    // 复制与分享操作按钮组，固定在弹层底部。
                    actionButtonsSection
                        .padding(.horizontal, 24)
                        .padding(.top, 6)
                        .padding(.bottom, 12)
                }
            }
            .background(NeiroTheme.background)
            .navigationTitle(NeiroLocalization.string("生成海报"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    // 完成操作按钮。
                    Button(NeiroLocalization.string("完成")) {
                        dismiss()
                    }
                    .buttonStyle(NeiroTextActionStyle())
                }
                .neiroToolbarActionBackground()
            }
            .task {
                await loadAndRender()
            }
        }
        // 固定为 0.55 屏高度展示 3:4 海报预览。
        .presentationDetents([.fraction(0.55)])
        .presentationDragIndicator(.visible)
    }

    // MARK: - 预览与交互组件

    @ViewBuilder
    private func posterPreview(width: CGFloat, height: CGFloat) -> some View {
        if let poster = renderedPoster {
            Image(uiImage: poster)
                .resizable()
                .scaledToFit()
                .frame(width: width, height: height)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .shadow(color: Color.black.opacity(0.35), radius: 14, y: 7)
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(NeiroTheme.surface)
                    .frame(width: width, height: height)
                ProgressView()
            }
        }
    }

    private var styleSelectorSection: some View {
        HStack(spacing: 22) {
            ForEach(PosterStyle.allCases) { style in
                Button {
                    guard selectedStyle != style else { return }
                    selectedStyle = style
                    renderPoster()
                } label: {
                    ZStack {
                        Circle()
                            .strokeBorder(
                                selectedStyle == style ? NeiroTheme.accentCrimson : Color.clear,
                                lineWidth: 2.5
                            )
                            .frame(width: 36, height: 36)

                        stylePreviewCircle(for: style)
                            .frame(width: 26, height: 26)
                            .clipShape(Circle())
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(style.displayName)
            }
        }
        .padding(.vertical, 4)
    }

    private func stylePreviewCircle(for style: PosterStyle) -> some View {
        Group {
            switch style {
            case .dynamicVibrant:
                LinearGradient(
                    colors: [Color(uiColor: dynamicPrimary), Color(uiColor: dynamicSecondary)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            case .matteDark:
                Color(red: 27/255, green: 26/255, blue: 30/255)
                    .overlay(Circle().strokeBorder(Color.white.opacity(0.35), lineWidth: 0.5))
            case .cleanLight:
                Color(red: 248/255, green: 248/255, blue: 250/255)
                    .overlay(Circle().strokeBorder(Color.black.opacity(0.25), lineWidth: 0.8))
            case .crimsonTint:
                LinearGradient(
                    colors: [NeiroTheme.accentCrimson, Color(red: 140/255, green: 20/255, blue: 40/255)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
        }
    }

    private var actionButtonsSection: some View {
        HStack(spacing: 14) {
            Button {
                copyPosterToClipboard()
            } label: {
                Label(NeiroLocalization.string("复制海报"), systemImage: "doc.on.doc")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(CompactSecondaryActionStyle())
            .disabled(renderedPoster == nil)

            Button {
                sharePoster()
            } label: {
                Label(NeiroLocalization.string("分享海报"), systemImage: "square.and.arrow.up")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(CompactPrimaryActionStyle())
            .disabled(renderedPoster == nil)
        }
    }

    // MARK: - 数据加载与高清渲染

    @MainActor
    private func loadAndRender() async {
        isRendering = true

        var decodedImage: UIImage?

        // 1. 从 API 下载原始图片数据并解码
        if let api {
            let url = api.coverURL(workId: work.id, type: "main")
            let req = ImageLoader.makeImageRequest(url, sourceContext: .asmrOne)
            if let data = try? await ImageLoader.imageData(for: req, session: ImageLoader.imageSession) {
                decodedImage = UIImage(data: data)
            }
        }

        // 2. 若网络下载不可用，回退至宽度大于等于 1000 像素的预加载图片
        if decodedImage == nil, let preloaded = preloadedImage {
            let pixelWidth = preloaded.cgImage?.width ?? Int(preloaded.size.width * preloaded.scale)
            if pixelWidth >= 1000 {
                decodedImage = preloaded
            }
        }

        self.coverImage = decodedImage

        // 3. 提取动态主色与辅色
        if let decodedImage {
            await extractDynamicColors(from: decodedImage)
        }

        // 4. 执行海报渲染
        renderPoster()
        isRendering = false
    }

    @MainActor
    private func extractDynamicColors(from image: UIImage) async {
        if let played = await ArtworkColorExtractor.shared.playedPalette(from: image, key: work.displayId),
           !played.colors.isEmpty {
            self.dynamicPrimary = played.colors[0]
            self.dynamicSecondary = played.colors.count > 1 ? played.colors[1] : played.colors[0]
        } else if let palette = await ArtworkColorExtractor.shared.palette(from: image) {
            self.dynamicPrimary = palette.lyricsSurface
            self.dynamicSecondary = palette.lightAccent ?? palette.lightSecondarySurface
        }
    }

    @MainActor
    private func renderPoster() {
        let card = WorkPolaroidCard(
            work: work,
            coverImage: coverImage,
            subtitle: subtitle,
            style: selectedStyle,
            dynamicPrimary: dynamicPrimary,
            dynamicSecondary: dynamicSecondary
        )
        let renderer = ImageRenderer(content: card)
        renderer.scale = 3.0
        renderer.proposedSize = ProposedViewSize(width: 400, height: 533.33)
        self.renderedPoster = renderer.uiImage
    }

    // MARK: - 复制与系统分享

    private func copyPosterToClipboard() {
        guard let poster = renderedPoster else { return }
        ClipboardFeedback.copyImage(poster, message: "已复制海报到剪贴板")
    }

    private func sharePoster() {
        guard let poster = renderedPoster,
              let data = poster.pngData() else { return }

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(work.displayId)-Neiro.png")
        try? data.write(to: tempURL, options: .atomic)

        if let onShare {
            onShare(tempURL)
            return
        }

        dismiss()
        ShareSheetPresenter.present(url: tempURL)
    }
}

/// 统合管理系统分享控制器弹出，避免弹层重叠产生白屏空壳。
enum ShareSheetPresenter {
    @MainActor
    static func present(url: URL) {
        guard let topVC = findTopViewController() else { return }

        let activityVC = UIActivityViewController(
            activityItems: [url],
            applicationActivities: nil
        )

        if let popover = activityVC.popoverPresentationController {
            popover.sourceView = topVC.view
            popover.sourceRect = CGRect(x: topVC.view.bounds.midX, y: topVC.view.bounds.midY, width: 0, height: 0)
            popover.permittedArrowDirections = []
        }

        topVC.present(activityVC, animated: true)
    }

    @MainActor
    private static func findTopViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }
        let window = scenes.flatMap(\.windows).first { $0.isKeyWindow }
            ?? scenes.first?.windows.first
        guard let root = window?.rootViewController else { return nil }

        var current: UIViewController = root
        while let presented = current.presentedViewController, !presented.isBeingDismissed {
            current = presented
        }
        return current
    }
}
