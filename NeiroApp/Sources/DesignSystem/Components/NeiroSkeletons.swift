import SwiftUI

/// 尊重“减弱动效”的全站扫光骨架基础块；仅使用 NeiroTheme 动态语义色，确保深浅主题与自定义色盘兼容。
struct NeiroSkeletonBlock: View {
    var cornerRadius: CGFloat = 6
    var opacity: Double = 0.85

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var sweepPhase: CGFloat = -1.0
    @State private var isPulsing = false

    var body: some View {
        let baseShape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        baseShape
            .fill(NeiroTheme.controlFill.opacity(opacity * ((!reduceMotion && isPulsing) ? 0.68 : 1.0)))
            .overlay {
                if !reduceMotion {
                    GeometryReader { proxy in
                        let width = max(proxy.size.width, 40)
                        let height = max(proxy.size.height, 24)
                        let bandW = max(width * 0.65, 36)
                        let bandH = height * 2.4
                        // 计入旋转后带体的水平投影半宽，确保任意宽高比都能完整扫过左右边界。
                        let halfProj = 0.5 * bandW * 0.9272 + 0.5 * bandH * 0.3746
                        let travel = 0.5 * width + halfProj
                        let cx = 0.5 * width + sweepPhase * travel
                        LinearGradient(
                            colors: [
                                .clear,
                                Color.white.opacity(colorScheme == .dark ? 0.22 : 0.62),
                                .clear
                            ],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                        .frame(width: bandW, height: bandH)
                        .rotationEffect(.degrees(22))
                        .position(x: cx, y: 0.5 * height)
                        .onAppear { startAnimations() }
                    }
                    .clipShape(baseShape)
                    .allowsHitTesting(false)
                }
            }
            .onDisappear { resetAnimations() }
            .onChange(of: reduceMotion) { _, newValue in
                if newValue { resetAnimations() }
            }
            .accessibilityHidden(true)
    }

    private func startAnimations() {
        sweepPhase = -1.0
        isPulsing = false
        withAnimation(.linear(duration: 1.25).repeatForever(autoreverses: false)) {
            sweepPhase = 1.0
        }
        withAnimation(.easeInOut(duration: 0.95).repeatForever(autoreverses: true)) {
            isPulsing = true
        }
    }

    private func resetAnimations() {
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) {
            sweepPhase = -1.0
            isPulsing = false
        }
    }
}

/// 首页、收藏、进度、榜单、分类与外源瀑布流共用的 1:1 双列作品卡片扫光骨架。
struct WorkGridSkeleton: View {
    var itemCount: Int = 6
    var showsChips: Bool = true
    var showsFooter: Bool = true

    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let columns = typeSize.isAccessibilitySize ? 1 : 2
        MasonryLayout(columns: columns, spacing: 12) {
            ForEach(0..<itemCount, id: \.self) { index in
                WorkCardSkeletonItem(
                    compactTitle: index.isMultiple(of: 3),
                    showsChips: showsChips,
                    showsFooter: showsFooter
                )
            }
        }
        .padding(.top, 5)
    }
}

private struct WorkCardSkeletonItem: View {
    let compactTitle: Bool
    let showsChips: Bool
    let showsFooter: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            NeiroSkeletonBlock(cornerRadius: 12)
                .aspectRatio(4 / 3, contentMode: .fit)

            VStack(alignment: .leading, spacing: 5) {
                NeiroSkeletonBlock(cornerRadius: 5)
                    .frame(height: 12)
                if !compactTitle {
                    NeiroSkeletonBlock(cornerRadius: 5)
                        .frame(maxWidth: .infinity)
                        .padding(.trailing, 34)
                        .frame(height: 12)
                }
            }

            NeiroSkeletonBlock(cornerRadius: 5)
                .padding(.trailing, 42)
                .frame(height: 11)

            if showsChips {
                HStack(spacing: 5) {
                    NeiroSkeletonBlock(cornerRadius: 6)
                        .frame(width: 44, height: 19)
                    NeiroSkeletonBlock(cornerRadius: 6)
                        .frame(width: 52, height: 19)
                    NeiroSkeletonBlock(cornerRadius: 6)
                        .frame(width: 38, height: 19)
                }
            }

            if showsFooter {
                NeiroSkeletonBlock(cornerRadius: 5)
                    .padding(.trailing, 64)
                    .frame(height: 11)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 播放列表卡片与添加歌单弹窗的 1:1 扫光骨架（70×70 圆角封面 + 标题 + 双圆角徽章占位）。
struct PlaylistListSkeleton: View {
    var count: Int = 5
    var horizontalPadding: CGFloat = 20

    var body: some View {
        VStack(spacing: 12) {
            ForEach(0..<count, id: \.self) { index in
                HStack(spacing: 14) {
                    NeiroSkeletonBlock(cornerRadius: 10)
                        .frame(width: 70, height: 70)

                    VStack(alignment: .leading, spacing: 8) {
                        NeiroSkeletonBlock(cornerRadius: 6)
                            .padding(.trailing, index.isMultiple(of: 2) ? 24 : 56)
                            .frame(height: 15)

                        HStack(spacing: 6) {
                            NeiroSkeletonBlock(cornerRadius: 6)
                                .frame(width: 48, height: 20)
                            NeiroSkeletonBlock(cornerRadius: 6)
                                .frame(width: 56, height: 20)
                        }
                    }

                    Spacer(minLength: 0)
                }
                .padding(14)
                .neiroCardSurface(cornerRadius: 15)
            }
        }
        .padding(.horizontal, horizontalPadding)
        .padding(.top, 10)
    }
}

/// 目录型外源、作品文件树、文件浏览器与本地字幕库列表共用的紧凑微卡扫光骨架。
struct DirectoryRowsSkeleton: View {
    var count: Int = 6
    var horizontalPadding: CGFloat = 20

    var body: some View {
        VStack(spacing: 4) {
            ForEach(0..<count, id: \.self) { index in
                HStack(spacing: 10) {
                    NeiroSkeletonBlock(cornerRadius: 5)
                        .frame(width: 18, height: 18)
                        .frame(width: 24)

                    VStack(alignment: .leading, spacing: 4) {
                        NeiroSkeletonBlock(cornerRadius: 4)
                            .padding(.trailing, CGFloat((index % 3) * 30 + 18))
                            .frame(height: 12)
                        NeiroSkeletonBlock(cornerRadius: 3.5)
                            .frame(width: index.isMultiple(of: 2) ? 98 : 124, height: 9)
                    }

                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
                .frame(minHeight: 42)
                .neiroCardSurface(cornerRadius: 9)
            }
        }
        .padding(.horizontal, horizontalPadding)
    }
}

/// 收听日历热力图与统计概览卡的扫光骨架。
struct StatsCardSkeleton: View {
    var showHeatmapGrid: Bool = true

    var body: some View {
        VStack(spacing: 14) {
            HStack(spacing: 10) {
                ForEach(0..<3, id: \.self) { _ in
                    VStack(alignment: .leading, spacing: 8) {
                        NeiroSkeletonBlock(cornerRadius: 4)
                            .frame(width: 44, height: 10)
                        NeiroSkeletonBlock(cornerRadius: 6)
                            .frame(height: 18)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .neiroCardSurface(cornerRadius: 12)
                }
            }

            if showHeatmapGrid {
                LazyVGrid(
                    columns: Array(repeating: GridItem(.flexible(), spacing: 5), count: 7),
                    spacing: 5
                ) {
                    ForEach(0..<35, id: \.self) { _ in
                        NeiroSkeletonBlock(cornerRadius: 5)
                            .aspectRatio(1, contentMode: .fit)
                    }
                }
                .padding(14)
                .neiroCardSurface(cornerRadius: 14)
            }
        }
    }
}

/// 预览弹窗（解析地址、图片、文本/字幕、PDF、视频）按介质形态匹配比例的扫光骨架画布。
struct FilePreviewSkeleton: View {
    enum Kind {
        case resolving
        case image
        case text
        case pdf
        case video
    }

    let kind: Kind
    var showsModeBar: Bool = false
    var showsEncodingBar: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch kind {
            case .resolving:
                framedContainer {
                    VStack(alignment: .leading, spacing: 14) {
                        NeiroSkeletonBlock(cornerRadius: 11)
                            .frame(height: 44)
                        paragraphLines(lineCounts: [4, 3, 3])
                        Spacer(minLength: 0)
                    }
                    .padding(16)
                }
            case .text:
                framedContainer {
                    VStack(alignment: .leading, spacing: 14) {
                        if showsModeBar {
                            HStack(spacing: 8) {
                                NeiroSkeletonBlock(cornerRadius: 9).frame(height: 36)
                                NeiroSkeletonBlock(cornerRadius: 9).frame(height: 36)
                            }
                        }
                        if showsEncodingBar {
                            NeiroSkeletonBlock(cornerRadius: 11).frame(height: 44)
                        }
                        paragraphLines(lineCounts: [4, 3, 3])
                        Spacer(minLength: 0)
                    }
                    .padding(16)
                }
            case .image:
                framedContainer {
                    VStack {
                        Spacer(minLength: 0)
                        NeiroSkeletonBlock(cornerRadius: 12)
                            .aspectRatio(4 / 3, contentMode: .fit)
                        Spacer(minLength: 0)
                    }
                    .padding(16)
                }
            case .pdf:
                framedContainer {
                    VStack(alignment: .leading, spacing: 14) {
                        VStack(alignment: .leading, spacing: 10) {
                            NeiroSkeletonBlock(cornerRadius: 5)
                                .frame(width: 180, height: 15)
                            paragraphLines(lineCounts: [3, 2])
                        }
                        .padding(16)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(NeiroTheme.background)
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(NeiroTheme.hairline, lineWidth: 0.8)
                        }

                        VStack(alignment: .leading, spacing: 9) {
                            NeiroSkeletonBlock(cornerRadius: 5).frame(height: 12)
                            NeiroSkeletonBlock(cornerRadius: 5).padding(.trailing, 72).frame(height: 12)
                        }
                        .padding(16)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(NeiroTheme.background.opacity(0.65))
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(NeiroTheme.hairline, lineWidth: 0.8)
                        }

                        Spacer(minLength: 0)
                    }
                    .padding(16)
                }
            case .video:
                framedContainer {
                    VStack(spacing: 14) {
                        Spacer(minLength: 0)
                        NeiroSkeletonBlock(cornerRadius: 12)
                            .aspectRatio(16 / 9, contentMode: .fit)
                        HStack(spacing: 10) {
                            NeiroSkeletonBlock(cornerRadius: 4).frame(width: 36, height: 10)
                            NeiroSkeletonBlock(cornerRadius: 3).frame(height: 6)
                            NeiroSkeletonBlock(cornerRadius: 4).frame(width: 36, height: 10)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(16)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    @ViewBuilder
    private func framedContainer<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(NeiroTheme.surface)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(NeiroTheme.hairline, lineWidth: 1)
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 16)
    }

    private func paragraphLines(lineCounts: [Int]) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            ForEach(Array(lineCounts.enumerated()), id: \.offset) { pIdx, lines in
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(0..<lines, id: \.self) { lIdx in
                        let trailing: CGFloat = (lIdx == lines - 1)
                            ? CGFloat(64 + ((pIdx * 28) % 60))
                            : CGFloat((lIdx * 18) % 36)
                        NeiroSkeletonBlock(cornerRadius: 5)
                            .padding(.trailing, trailing)
                            .frame(height: 13)
                    }
                }
            }
        }
    }
}

/// 首页/设置页「继续收听」横向卡片专属骨架（对齐 176×66 渐变封面卡 + RJ 号与播放时间 2 行占位）。
struct ContinueListeningSkeleton: View {
    var count: Int = 2

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            NeiroSkeletonBlock(cornerRadius: 4)
                .frame(width: 68, height: 15)
                .padding(.horizontal, 4)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(0..<count, id: \.self) { index in
                        VStack(alignment: .leading, spacing: 5) {
                            NeiroSkeletonBlock(cornerRadius: 4)
                                .frame(width: index == 0 ? 78 : 70, height: 13)
                            NeiroSkeletonBlock(cornerRadius: 4)
                                .frame(width: index == 0 ? 52 : 46, height: 10)
                        }
                        .padding(.leading, 66)
                        .padding(.trailing, 10)
                        .frame(width: 176, height: 66, alignment: .leading)
                        .background(alignment: .leading) {
                            NeiroInsetGradientArtworkLayer(
                                inset: 6,
                                cornerRadius: 5,
                                maxArtworkWidth: 82,
                                widthRatio: 0.46,
                                isSkeleton: true
                            )
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                        .neiroCardSurface(cornerRadius: 13)
                    }
                }
                .padding(.horizontal, 4)
            }
        }
    }
}

/// 收听时间轴专属骨架（对齐 7pt 内缩渐隐封面流光 + 跨渐隐尾端单行标题、音轨与底行摘要占位）。
struct ListeningTimelineSkeleton: View {
    var count: Int = 3
    var horizontalPadding: CGFloat = 20

    var body: some View {
        VStack(spacing: 10) {
            ForEach(0..<count, id: \.self) { index in
                ZStack(alignment: .leading) {
                    VStack(alignment: .leading, spacing: 6) {
                        NeiroSkeletonBlock(cornerRadius: 5)
                            .padding(.trailing, index.isMultiple(of: 2) ? 14 : 42)
                            .frame(height: 13)
                        NeiroSkeletonBlock(cornerRadius: 4)
                            .padding(.trailing, 56)
                            .frame(height: 10)
                        HStack(spacing: 6) {
                            NeiroSkeletonBlock(cornerRadius: 4)
                                .frame(width: index.isMultiple(of: 2) ? 88 : 54, height: 9)
                            Spacer(minLength: 4)
                            if index.isMultiple(of: 2) {
                                NeiroSkeletonBlock(cornerRadius: 3)
                                    .frame(width: 12, height: 9)
                            }
                        }
                        .padding(.top, 2)
                    }
                    .padding(.leading, 72)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, minHeight: 72, alignment: .leading)
                    .background {
                        NeiroInsetGradientArtworkLayer(
                            inset: 7,
                            cornerRadius: 6,
                            maxArtworkWidth: 96,
                            widthRatio: 0.44,
                            isSkeleton: true
                        )
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .neiroCardSurface(cornerRadius: 12)
                    .padding(.leading, 48)
                    .overlay(alignment: .leading) {
                        VStack(spacing: 4) {
                            NeiroSkeletonBlock(cornerRadius: 3)
                                .frame(width: 28, height: 9)
                            Circle()
                                .fill(NeiroTheme.accentCrimson.opacity(0.45))
                                .frame(width: 6, height: 6)
                            if index < count - 1 {
                                RoundedRectangle(cornerRadius: 1, style: .continuous)
                                    .fill(NeiroTheme.hairline)
                                    .frame(width: 1.5)
                                    .frame(maxHeight: .infinity)
                            } else {
                                Spacer(minLength: 0)
                            }
                        }
                        .frame(width: 40)
                        .frame(maxHeight: .infinity, alignment: .top)
                        .padding(.top, 6)
                    }
                }
            }
        }
        .padding(.horizontal, horizontalPadding)
    }
}

/// 收听统计页中「癖好雷达」卡片与开放背景「昼夜作息」视区的扫光骨架。
struct TasteDigestCardsSkeleton: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 30) {
            VStack(alignment: .leading, spacing: 12) {
                NeiroSkeletonBlock(cornerRadius: 5).frame(width: 78, height: 18)

                VStack(alignment: .leading, spacing: 11) {
                    HStack(spacing: 10) {
                        ForEach(0..<3, id: \.self) { _ in
                            VStack(alignment: .leading, spacing: 5) {
                                HStack {
                                    NeiroSkeletonBlock(cornerRadius: 4).frame(width: 44, height: 10)
                                    Spacer(minLength: 2)
                                    NeiroSkeletonBlock(cornerRadius: 4).frame(width: 24, height: 10)
                                }
                                NeiroSkeletonBlock(cornerRadius: 2).frame(height: 3.5)
                            }
                        }
                    }

                    Rectangle()
                        .fill(NeiroTheme.hairline)
                        .frame(height: 0.5)

                    HStack {
                        NeiroSkeletonBlock(cornerRadius: 4).frame(width: 96, height: 11)
                        Spacer()
                        NeiroSkeletonBlock(cornerRadius: 4).frame(width: 96, height: 11)
                    }
                }
                .padding(14)
                .neiroCardSurface(cornerRadius: 12)
            }

            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    NeiroSkeletonBlock(cornerRadius: 5).frame(width: 78, height: 18)
                    Spacer()
                    NeiroSkeletonBlock(cornerRadius: 5).frame(width: 72, height: 13)
                }

                HStack(alignment: .bottom, spacing: 3) {
                    ForEach(0..<24, id: \.self) { idx in
                        let heights: [CGFloat] = [10, 8, 9, 12, 16, 20, 26, 36, 44, 38, 22, 14, 12, 18, 28, 42, 52, 46, 32, 16, 10, 8, 8, 9]
                        NeiroSkeletonBlock(cornerRadius: 2)
                            .frame(maxWidth: .infinity)
                            .frame(height: heights[idx % heights.count])
                    }
                }
                .frame(height: 58, alignment: .bottom)

                NeiroSkeletonBlock(cornerRadius: 2).frame(height: 5)
            }
        }
        .padding(.horizontal, 20)
    }
}

/// 癖好雷达全页专用骨架（支持玉玦罗盘与华夫饼图两种视觉形态，入场零阻塞）。
struct TasteRadarSkeleton: View {
    var showsWaffle: Bool = false

    var body: some View {
        VStack(spacing: 20) {
            VStack(spacing: 16) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 6) {
                        NeiroSkeletonBlock(cornerRadius: 5).frame(width: 80, height: 17)
                        NeiroSkeletonBlock(cornerRadius: 4).frame(width: 146, height: 11)
                    }
                    Spacer()
                    NeiroSkeletonBlock(cornerRadius: 8).frame(width: 122, height: 28)
                }

                if showsWaffle {
                    LazyVGrid(
                        columns: Array(repeating: GridItem(.flexible(), spacing: 3), count: 12),
                        spacing: 3
                    ) {
                        ForEach(0..<96, id: \.self) { _ in
                            NeiroSkeletonBlock(cornerRadius: 2).aspectRatio(1, contentMode: .fit)
                        }
                    }
                    .frame(maxWidth: 230)
                    .padding(.vertical, 8)
                } else {
                    ZStack {
                        Circle()
                            .stroke(NeiroTheme.controlFill.opacity(0.8), lineWidth: 16)
                            .frame(width: 190, height: 190)
                        Circle()
                            .stroke(NeiroTheme.controlFill.opacity(0.65), lineWidth: 14)
                            .frame(width: 132, height: 132)
                        Circle()
                            .stroke(NeiroTheme.controlFill.opacity(0.5), lineWidth: 10)
                            .frame(width: 82, height: 82)
                    }
                    .padding(.vertical, 8)
                }

                HStack(spacing: 8) {
                    ForEach(0..<4, id: \.self) { _ in
                        NeiroSkeletonBlock(cornerRadius: 6).frame(width: 78, height: 24)
                    }
                }
            }
            .padding(16)
            .neiroCardSurface(cornerRadius: 12)

            VStack(alignment: .leading, spacing: 10) {
                NeiroSkeletonBlock(cornerRadius: 5).frame(width: 120, height: 14)
                VStack(spacing: 10) {
                    ForEach(0..<3, id: \.self) { _ in
                        HStack(spacing: 10) {
                            NeiroSkeletonBlock(cornerRadius: 4).frame(width: 20, height: 13)
                            NeiroSkeletonBlock(cornerRadius: 7).frame(width: 44, height: 44)
                            VStack(alignment: .leading, spacing: 6) {
                                NeiroSkeletonBlock(cornerRadius: 4).frame(width: 130, height: 10)
                                NeiroSkeletonBlock(cornerRadius: 5).frame(height: 13)
                            }
                            Spacer()
                        }
                    }
                }
                .padding(12)
                .neiroCardSurface(cornerRadius: 12)
            }

            VStack(alignment: .leading, spacing: 10) {
                NeiroSkeletonBlock(cornerRadius: 5).frame(width: 104, height: 14)
                VStack(spacing: 12) {
                    ForEach(0..<3, id: \.self) { idx in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                NeiroSkeletonBlock(cornerRadius: 4).frame(width: 96, height: 11)
                                Spacer()
                                NeiroSkeletonBlock(cornerRadius: 4).frame(width: 74, height: 11)
                            }
                            NeiroSkeletonBlock(cornerRadius: 2)
                                .padding(.trailing, CGFloat(idx * 42))
                                .frame(height: 3)
                        }
                    }
                }
                .padding(14)
                .neiroCardSurface(cornerRadius: 12)
            }
        }
    }
}

/// 作品详情页「关联作品」横向卡片条专用骨架。
struct RelatedWorksRowSkeleton: View {
    var cardWidth: CGFloat = 148
    var count: Int = 3

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: 12) {
                ForEach(0..<count, id: \.self) { _ in
                    VStack(alignment: .leading, spacing: 6) {
                        NeiroSkeletonBlock(cornerRadius: 10)
                            .frame(width: cardWidth, height: cardWidth)
                        NeiroSkeletonBlock(cornerRadius: 4)
                            .frame(width: cardWidth - 14, height: 12)
                        NeiroSkeletonBlock(cornerRadius: 4)
                            .frame(width: cardWidth * 0.62, height: 10)
                    }
                }
            }
            .padding(.horizontal, 20)
        }
    }
}

/// 拍立得海报生成弹窗 3:4 预览占位骨架。
struct WorkPolaroidPosterSkeleton: View {
    let width: CGFloat
    let height: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            NeiroSkeletonBlock(cornerRadius: 8)
                .aspectRatio(1, contentMode: .fit)
            NeiroSkeletonBlock(cornerRadius: 4)
                .frame(height: 12)
            NeiroSkeletonBlock(cornerRadius: 4)
                .padding(.trailing, 32)
                .frame(height: 10)
            Spacer(minLength: 0)
            HStack {
                NeiroSkeletonBlock(cornerRadius: 4)
                    .frame(width: 58, height: 10)
                Spacer()
                NeiroSkeletonBlock(cornerRadius: 4)
                    .frame(width: 24, height: 24)
            }
        }
        .padding(12)
        .frame(width: width, height: height)
        .neiroCardSurface(cornerRadius: 12)
    }
}

/// 本地字幕包或字幕列表的紧凑行骨架。
struct SubtitleRowsSkeleton: View {
    var count: Int = 4

    var body: some View {
        VStack(spacing: 10) {
            ForEach(0..<count, id: \.self) { idx in
                HStack(spacing: 12) {
                    NeiroSkeletonBlock(cornerRadius: 8)
                        .frame(width: 30, height: 30)
                    VStack(alignment: .leading, spacing: 6) {
                        NeiroSkeletonBlock(cornerRadius: 5)
                            .padding(.trailing, idx.isMultiple(of: 2) ? 16 : 46)
                            .frame(height: 13)
                        NeiroSkeletonBlock(cornerRadius: 4)
                            .frame(width: 108, height: 10)
                    }
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .neiroCardSurface(cornerRadius: 12)
            }
        }
    }
}

/// 运行日志异步载入磁盘历史时的流光列表骨架。
struct RuntimeLogSkeleton: View {
    var count: Int = 6

    var body: some View {
        VStack(spacing: 0) {
            ForEach(0..<count, id: \.self) { index in
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        NeiroSkeletonBlock(cornerRadius: 4)
                            .frame(width: 44, height: 12)
                        NeiroSkeletonBlock(cornerRadius: 6)
                            .frame(width: 58, height: 15)
                        Spacer(minLength: 8)
                        NeiroSkeletonBlock(cornerRadius: 4)
                            .frame(width: 70, height: 11)
                    }
                    NeiroSkeletonBlock(cornerRadius: 5)
                        .padding(.trailing, index.isMultiple(of: 2) ? 18 : 44)
                        .frame(height: 13)
                    if !index.isMultiple(of: 3) {
                        NeiroSkeletonBlock(cornerRadius: 5)
                            .padding(.trailing, index.isMultiple(of: 2) ? 92 : 124)
                            .frame(height: 13)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                if index < count - 1 {
                    Divider()
                }
            }
        }
        .neiroCardSurface(cornerRadius: 12)
    }
}
