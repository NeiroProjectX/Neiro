import SwiftUI

/// 全局骨架扫光与呼吸节律时钟；以系统参考时间为基准计算相位，保证懒加载条目、跨组件块与交叉淡入副本严格同相、零重置闪烁。
enum NeiroSkeletonClock {
    static let sweepDuration: TimeInterval = 1.25
    static let pulseHalfDuration: TimeInterval = 0.95

    /// 返回 `[0, 1)` 区间内归一化后的线性扫光进度。
    static func normalizedProgress(at time: TimeInterval, duration: TimeInterval) -> Double {
        guard time.isFinite, duration > 0 else { return 0 }
        let remainder = time.truncatingRemainder(dividingBy: duration) / duration
        let normalized = remainder < 0 ? remainder + 1 : remainder
        return normalized >= 1 ? 0 : normalized
    }

    /// 计算 `[-1, 1)` 扫光中心偏移倍率。
    static func sweepPhase(at time: TimeInterval) -> CGFloat {
        CGFloat(normalizedProgress(at: time, duration: sweepDuration) * 2.0 - 1.0)
    }

    /// 计算平滑循环的底色透明度倍率（对齐 `0.68...1.0` 呼吸区间）。
    static func pulseMultiplier(at time: TimeInterval) -> Double {
        guard time.isFinite else { return 1.0 }
        let wave = 0.5 + 0.5 * cos(time * (.pi / pulseHalfDuration))
        return 0.68 + 0.32 * wave
    }
}

/// 尊重“减弱动效”的全站扫光骨架基础块；仅使用 NeiroTheme 动态语义色，确保深浅主题与自定义色盘兼容。
struct NeiroSkeletonBlock: View {
    var cornerRadius: CGFloat = 6
    var opacity: Double = 0.85

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let baseShape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if reduceMotion {
            baseShape
                .fill(NeiroTheme.controlFill.opacity(opacity))
                .accessibilityHidden(true)
        } else {
            TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: false)) { timeline in
                let elapsed = timeline.date.timeIntervalSinceReferenceDate
                let pulseOpacity = opacity * NeiroSkeletonClock.pulseMultiplier(at: elapsed)
                let sweepPhase = NeiroSkeletonClock.sweepPhase(at: elapsed)
                let baseColor = NeiroTheme.controlFill.opacity(pulseOpacity)
                let highlightColor = Color.white.opacity(colorScheme == .dark ? 0.22 : 0.62)

                Canvas { context, size in
                    guard size.width > 0, size.height > 0 else { return }
                    let rect = CGRect(origin: .zero, size: size)
                    let path = baseShape.path(in: rect)
                    context.fill(path, with: .color(baseColor))
                    context.clip(to: path)

                    let bandW = max(size.width * 0.65, 36)
                    let bandH = max(size.height, 24) * 2.4
                    // 计入旋转后带体的水平投影半宽，确保任意宽高比都能完整扫过左右边界。
                    let halfProj = 0.5 * bandW * 0.9272 + 0.5 * bandH * 0.3746
                    let travel = 0.5 * size.width + halfProj
                    let cx = 0.5 * size.width + sweepPhase * travel

                    context.translateBy(x: cx, y: 0.5 * size.height)
                    context.rotate(by: .degrees(22))
                    let bandRect = CGRect(x: -0.5 * bandW, y: -0.5 * bandH, width: bandW, height: bandH)
                    context.fill(
                        Path(bandRect),
                        with: .linearGradient(
                            Gradient(colors: [.clear, highlightColor, .clear]),
                            startPoint: CGPoint(x: bandRect.minX, y: bandRect.midY),
                            endPoint: CGPoint(x: bandRect.maxX, y: bandRect.midY)
                        )
                    )
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

/// 首页、收藏、进度、榜单、分类与外源瀑布流共用的 1:1 作品占位扫光骨架，
/// 根据当前布局模式自动匹配双列卡片或单列列表卡片几何。
struct WorkGridSkeleton: View {
    var itemCount: Int = 6
    var showsChips: Bool = true
    var showsFooter: Bool = true

    @Environment(\.dynamicTypeSize) private var typeSize
    @AppStorage(InteractionPreferencesKeys.workCardLayoutMode) private var storedLayoutModeRaw = WorkCardLayoutMode.grid.rawValue
    @AppStorage(InteractionPreferencesKeys.cardTagDensity) private var storedDensityRaw = CardDensity.detail.rawValue
    @AppStorage(InteractionPreferencesKeys.listCoverEffect) private var storedCoverEffectRaw = ListCoverEffect.standard.rawValue

    private var effectiveLayoutMode: WorkCardLayoutMode {
        WorkCardLayoutMode(rawValue: storedLayoutModeRaw) ?? .grid
    }

    private var isCompactTags: Bool {
        (CardDensity(rawValue: storedDensityRaw) ?? .detail) == .compact
    }

    private var isFadeCover: Bool {
        (ListCoverEffect(rawValue: storedCoverEffectRaw) ?? .standard) == .fade
    }

    var body: some View {
        if effectiveLayoutMode == .list {
            // 固定占位卡片数较少，直接全量挂载以消除可视底边延迟实例化导致的首帧错相。
            VStack(spacing: 16) {
                ForEach(0..<itemCount, id: \.self) { index in
                    WorkListSkeletonItem(
                        isFadeCover: isFadeCover,
                        isCompactTags: isCompactTags,
                        showsTags: showsChips && !index.isMultiple(of: 4)
                    )
                }
            }
            .padding(.top, 5)
        } else {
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
}

/// 列表模式下与 `ExperimentalListWorkCardContent` 1:1 几何对齐的扫光骨架卡片。
private struct WorkListSkeletonItem: View {
    let isFadeCover: Bool
    let isCompactTags: Bool
    let showsTags: Bool

    private var coverWidth: CGFloat {
        isFadeCover ? ExperimentalListCoverMetrics.fadeSize.width : ExperimentalListCoverMetrics.standardSize.width
    }
    private var coverHeight: CGFloat {
        isFadeCover ? ExperimentalListCoverMetrics.fadeSize.height : ExperimentalListCoverMetrics.standardSize.height
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if isFadeCover {
                ZStack(alignment: .leading) {
                    skeletonCover
                    skeletonInfo
                        .padding(.leading, ExperimentalListCoverMetrics.fadeTextLeading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                HStack(alignment: .center, spacing: 10) {
                    skeletonCover
                    skeletonInfo
                }
            }

            if showsTags && !isCompactTags {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 5) {
                        NeiroSkeletonBlock(cornerRadius: 5).frame(width: 50, height: 18)
                        NeiroSkeletonBlock(cornerRadius: 5).frame(width: 58, height: 18)
                        NeiroSkeletonBlock(cornerRadius: 5).frame(width: 36, height: 18)
                        NeiroSkeletonBlock(cornerRadius: 5).frame(width: 40, height: 18)
                        Spacer(minLength: 0)
                    }
                    HStack(spacing: 5) {
                        NeiroSkeletonBlock(cornerRadius: 5).frame(width: 64, height: 18)
                        NeiroSkeletonBlock(cornerRadius: 5).frame(width: 42, height: 18)
                        NeiroSkeletonBlock(cornerRadius: 5).frame(width: 48, height: 18)
                        Spacer(minLength: 0)
                    }
                }
            }
        }
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private var skeletonCover: some View {
        Group {
            if isFadeCover {
                NeiroSkeletonBlock(cornerRadius: 10)
                    .mask {
                        ExperimentalListCoverMetrics.fadeMask
                    }
            } else {
                NeiroSkeletonBlock(cornerRadius: 10)
            }
        }
        .frame(width: coverWidth, height: coverHeight)
    }

    private var skeletonInfo: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                NeiroSkeletonBlock(cornerRadius: 4)
                    .frame(width: 82, height: 11)
                Spacer(minLength: 4)
                NeiroSkeletonBlock(cornerRadius: 4)
                    .frame(width: 52, height: 10)
            }
            if isCompactTags && showsTags {
                VStack(alignment: .leading, spacing: 5) {
                    NeiroSkeletonBlock(cornerRadius: 5)
                        .frame(height: 12)
                    NeiroSkeletonBlock(cornerRadius: 5)
                        .padding(.trailing, 42)
                        .frame(height: 12)
                    HStack(spacing: 4) {
                        NeiroSkeletonBlock(cornerRadius: 4.5).frame(width: 50, height: 17)
                        NeiroSkeletonBlock(cornerRadius: 4.5).frame(width: 36, height: 17)
                        NeiroSkeletonBlock(cornerRadius: 4.5).frame(width: 44, height: 17)
                        NeiroSkeletonBlock(cornerRadius: 4.5).frame(width: 26, height: 17)
                        Spacer(minLength: 0)
                    }
                }
                .frame(maxHeight: .infinity, alignment: .center)
            } else {
                Spacer(minLength: 2)
                VStack(alignment: .leading, spacing: 5) {
                    NeiroSkeletonBlock(cornerRadius: 5)
                        .frame(height: 12)
                    NeiroSkeletonBlock(cornerRadius: 5)
                        .padding(.trailing, 36)
                        .frame(height: 12)
                }
                Spacer(minLength: 2)
            }
            HStack(spacing: 8) {
                NeiroSkeletonBlock(cornerRadius: 4)
                    .frame(height: 11)
                NeiroSkeletonBlock(cornerRadius: 4)
                    .frame(width: 72, height: 11)
            }
        }
        .frame(height: coverHeight, alignment: .topLeading)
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

/// 作品文件树专属骨架：对齐「面包屑路径条 + 分割线 + 文件夹/音轨混合行」，避免加载前后跳变。
struct WorkFileTreeSkeleton: View {
    var showsCacheButton: Bool = true
    var breadcrumbSegmentCount: Int = 2
    var folderCount: Int = 2
    var fileCount: Int = 3
    var horizontalPadding: CGFloat = 16

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                HStack(spacing: 6) {
                    NeiroSkeletonBlock(cornerRadius: 6)
                        .frame(width: 58, height: 22)
                    if breadcrumbSegmentCount > 1 {
                        NeiroSkeletonBlock(cornerRadius: 2)
                            .frame(width: 6, height: 8)
                        NeiroSkeletonBlock(cornerRadius: 6)
                            .frame(width: 72, height: 22)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if showsCacheButton {
                    NeiroSkeletonBlock(cornerRadius: 6)
                        .frame(width: 44, height: 22)
                }
            }
            .modifier(NeiroBreadcrumbTrackModifier())
            .padding(.horizontal, horizontalPadding)

            Rectangle()
                .fill(NeiroTheme.hairline)
                .frame(height: 0.5)
                .padding(.horizontal, 20)
                .padding(.top, 9)
                .padding(.bottom, 4)

            VStack(spacing: 5) {
                ForEach(0..<folderCount, id: \.self) { index in
                    HStack(spacing: 10) {
                        NeiroSkeletonBlock(cornerRadius: 4)
                            .frame(width: 18, height: 15)
                            .frame(width: 22)

                        NeiroSkeletonBlock(cornerRadius: 4)
                            .frame(width: index.isMultiple(of: 2) ? 116 : 148, height: 12)

                        Spacer(minLength: 0)

                        NeiroSkeletonBlock(cornerRadius: 3)
                            .frame(width: 18, height: 10)

                        NeiroSkeletonBlock(cornerRadius: 2)
                            .frame(width: 7, height: 10)
                    }
                    .padding(.horizontal, 11)
                    .padding(.vertical, 7)
                    .frame(minHeight: 38, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .neiroCardSurface(cornerRadius: 9)
                }

                ForEach(0..<fileCount, id: \.self) { index in
                    HStack(spacing: 10) {
                        NeiroSkeletonBlock(cornerRadius: 5)
                            .frame(width: 17, height: 17)
                            .frame(width: 22)

                        VStack(alignment: .leading, spacing: 2.5) {
                            NeiroSkeletonBlock(cornerRadius: 4)
                                .padding(.trailing, CGFloat((index % 3) * 28 + 18))
                                .frame(height: 14)
                            NeiroSkeletonBlock(cornerRadius: 3.5)
                                .frame(width: index == 1 ? 88 : 118, height: 10.5)
                        }

                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .frame(minHeight: 42, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .neiroCardSurface(cornerRadius: 9)
                }
            }
            .padding(.horizontal, horizontalPadding)
            .padding(.top, 3)
        }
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
                    VStack(alignment: .leading, spacing: 12) {
                        NeiroSkeletonBlock(cornerRadius: 10)
                            .frame(height: 38)
                        paragraphLines(lineCounts: [3, 3, 2])
                    }
                    .padding(16)
                }
            case .text:
                framedContainer {
                    VStack(alignment: .leading, spacing: 12) {
                        if showsModeBar {
                            HStack(spacing: 8) {
                                NeiroSkeletonBlock(cornerRadius: 8).frame(height: 34)
                                NeiroSkeletonBlock(cornerRadius: 8).frame(height: 34)
                            }
                        }
                        if showsEncodingBar {
                            NeiroSkeletonBlock(cornerRadius: 10).frame(height: 38)
                        }
                        paragraphLines(lineCounts: [3, 3, 2])
                    }
                    .padding(16)
                }
            case .image:
                framedContainer {
                    VStack {
                        NeiroSkeletonBlock(cornerRadius: 12)
                            .aspectRatio(4 / 3, contentMode: .fit)
                    }
                    .padding(16)
                }
            case .pdf:
                framedContainer {
                    VStack(alignment: .leading, spacing: 12) {
                        VStack(alignment: .leading, spacing: 9) {
                            NeiroSkeletonBlock(cornerRadius: 5)
                                .frame(width: 180, height: 15)
                            paragraphLines(lineCounts: [3, 2])
                        }
                        .padding(14)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(NeiroTheme.background)
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(NeiroTheme.hairline, lineWidth: 0.8)
                        }

                        VStack(alignment: .leading, spacing: 8) {
                            NeiroSkeletonBlock(cornerRadius: 5).frame(height: 12)
                            NeiroSkeletonBlock(cornerRadius: 5).padding(.trailing, 72).frame(height: 12)
                        }
                        .padding(14)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(NeiroTheme.background.opacity(0.65))
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(NeiroTheme.hairline, lineWidth: 0.8)
                        }
                    }
                    .padding(16)
                }
            case .video:
                framedContainer {
                    VStack(spacing: 14) {
                        NeiroSkeletonBlock(cornerRadius: 12)
                            .aspectRatio(16 / 9, contentMode: .fit)
                        HStack(spacing: 10) {
                            NeiroSkeletonBlock(cornerRadius: 4).frame(width: 36, height: 10)
                            NeiroSkeletonBlock(cornerRadius: 3).frame(height: 6)
                            NeiroSkeletonBlock(cornerRadius: 4).frame(width: 36, height: 10)
                        }
                    }
                    .padding(16)
                }
            }
        }
        .frame(minHeight: 0)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .clipped()
    }

    @ViewBuilder
    private func framedContainer<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        // 用禁用滚动的 ScrollView 承接骨架内容，确保半屏 .medium 高度下多余段落被裁剪而不向上顶出顶栏。
        ScrollView(.vertical, showsIndicators: false) {
            content()
                .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .scrollDisabled(true)
        .frame(minHeight: 0)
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
        VStack(alignment: .leading, spacing: 14) {
            ForEach(Array(lineCounts.enumerated()), id: \.offset) { pIdx, lines in
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(0..<lines, id: \.self) { lIdx in
                        let trailing: CGFloat = (lIdx == lines - 1)
                            ? CGFloat(64 + ((pIdx * 28) % 60))
                            : CGFloat((lIdx * 18) % 36)
                        NeiroSkeletonBlock(cornerRadius: 5)
                            .padding(.trailing, trailing)
                            .frame(height: 12)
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

/// 播放历史与收听日历明细共用的整卡行式骨架（对齐 44×44 封面、3～4 行文字与右箭头）。
struct PlaybackHistorySkeleton: View {
    var count: Int = 6
    var horizontalPadding: CGFloat = 20

    var body: some View {
        VStack(spacing: 0) {
            ForEach(0..<count, id: \.self) { idx in
                HStack(spacing: 12) {
                    NeiroSkeletonBlock(cornerRadius: 8)
                        .frame(width: 44, height: 44)

                    VStack(alignment: .leading, spacing: 8) {
                        NeiroSkeletonBlock(cornerRadius: 5)
                            .padding(.trailing, idx.isMultiple(of: 2) ? 18 : 48)
                            .frame(height: 15)

                        NeiroSkeletonBlock(cornerRadius: 4)
                            .frame(width: idx.isMultiple(of: 2) ? 92 : 118, height: 11)

                        HStack(spacing: 8) {
                            NeiroSkeletonBlock(cornerRadius: 4)
                                .frame(width: idx.isMultiple(of: 2) ? 128 : 96, height: 11)
                            NeiroSkeletonBlock(cornerRadius: 4)
                                .frame(width: 58, height: 10)
                        }

                        NeiroSkeletonBlock(cornerRadius: 3.5)
                            .frame(width: 78, height: 9)
                    }

                    Spacer(minLength: 8)

                    NeiroSkeletonBlock(cornerRadius: 3)
                        .frame(width: 8, height: 12)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .frame(minHeight: 44)

                if idx < count - 1 {
                    Divider().padding(.leading, 60)
                }
            }
        }
        .neiroCardSurface(cornerRadius: 12)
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

/// 外源个人统计页专属开放背景扫光骨架：1:1 匹配无卡片「来源分布」与「昼夜作息」，无癖好雷达外框。
struct ExternalStatsDigestSkeleton: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    NeiroSkeletonBlock(cornerRadius: 5).frame(width: 72, height: 16)
                    Spacer(minLength: 6)
                    NeiroSkeletonBlock(cornerRadius: 4).frame(width: 34, height: 12)
                }
                NeiroSkeletonBlock(cornerRadius: 2.5).frame(height: 6)
                HStack(spacing: 12) {
                    NeiroSkeletonBlock(cornerRadius: 4).frame(width: 58, height: 12)
                    NeiroSkeletonBlock(cornerRadius: 4).frame(width: 54, height: 12)
                    NeiroSkeletonBlock(cornerRadius: 4).frame(width: 50, height: 12)
                    Spacer(minLength: 0)
                }
            }

            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    NeiroSkeletonBlock(cornerRadius: 5).frame(width: 72, height: 16)
                    Spacer()
                    NeiroSkeletonBlock(cornerRadius: 4).frame(width: 76, height: 12)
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
                NeiroSkeletonBlock(cornerRadius: 2.5).frame(height: 5)
            }
        }
        .padding(.horizontal, 20)
    }
}

/// 目录单曲渐隐封面卡专属骨架（86pt 等高，1:1 对齐有进度标与无进度居中两态卡片）。
struct DirectoryTracksSkeleton: View {
    var count: Int = 3
    var showsProgressBadge: Bool = false
    var showsSiteCode: Bool = true
    var horizontalPadding: CGFloat = 14

    var body: some View {
        VStack(spacing: 10) {
            ForEach(0..<count, id: \.self) { idx in
                VStack(alignment: .leading, spacing: showsProgressBadge ? 4 : 6) {
                    if showsProgressBadge {
                        HStack(spacing: 6) {
                            NeiroSkeletonBlock(cornerRadius: 5).frame(width: 34, height: 15)
                            Spacer(minLength: 4)
                            if showsSiteCode {
                                NeiroSkeletonBlock(cornerRadius: 3).frame(width: 20, height: 10)
                            }
                        }
                    }
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        NeiroSkeletonBlock(cornerRadius: 4)
                            .padding(.trailing, idx.isMultiple(of: 2) ? 18 : 42)
                            .frame(height: 13)
                        if !showsProgressBadge && showsSiteCode {
                            NeiroSkeletonBlock(cornerRadius: 3).frame(width: 20, height: 10)
                        }
                    }
                    HStack(spacing: 8) {
                        NeiroSkeletonBlock(cornerRadius: 3.5).frame(width: 96, height: 10)
                        Spacer(minLength: 4)
                        NeiroSkeletonBlock(cornerRadius: 3.5).frame(width: 78, height: 10)
                    }
                }
                .padding(.leading, 90)
                .padding(.trailing, 12)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .center)
                .frame(height: 86)
                .background(alignment: .leading) {
                    NeiroInsetGradientArtworkLayer(
                        inset: 6,
                        cornerRadius: 7,
                        maxArtworkWidth: 104,
                        widthRatio: 0.38,
                        isSkeleton: true
                    )
                }
                .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                .neiroCardSurface(cornerRadius: 13)
            }
        }
        .padding(.horizontal, horizontalPadding)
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

/// 作品详情页「关联作品」横向卡片条专用骨架；列表模式下自动切换为横向列表卡片骨架。
struct RelatedWorksRowSkeleton: View {
    var cardWidth: CGFloat = 148
    var count: Int = 3

    @AppStorage(InteractionPreferencesKeys.workCardLayoutMode) private var storedLayoutModeRaw = WorkCardLayoutMode.grid.rawValue
    @AppStorage(InteractionPreferencesKeys.cardTagDensity) private var storedDensityRaw = CardDensity.detail.rawValue
    @AppStorage(InteractionPreferencesKeys.listCoverEffect) private var storedCoverEffectRaw = ListCoverEffect.standard.rawValue

    private var effectiveLayoutMode: WorkCardLayoutMode {
        WorkCardLayoutMode(rawValue: storedLayoutModeRaw) ?? .grid
    }

    private var isCompactTags: Bool {
        (CardDensity(rawValue: storedDensityRaw) ?? .detail) == .compact
    }

    private var isFadeCover: Bool {
        (ListCoverEffect(rawValue: storedCoverEffectRaw) ?? .standard) == .fade
    }

    var body: some View {
        if effectiveLayoutMode == .list {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 16) {
                    ForEach(0..<max(2, count), id: \.self) { _ in
                        WorkListSkeletonItem(
                            isFadeCover: isFadeCover,
                            isCompactTags: isCompactTags,
                            showsTags: true
                        )
                        .frame(width: 296)
                    }
                }
                .padding(.horizontal, 20)
            }
        } else {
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

/// 富详情外部来源头部元数据流光骨架（标题、DLsite 评分/时长/销量、社团/声优、价格/分级、语言切换、收藏/标记/列表动作栏与圆角标签块）。
struct RichExternalMetadataSkeleton: View {
    var showsLanguageSlots: Bool = false
    var showsPersonalActionBar: Bool = false
    var titleLineCount: Int = 2

    private let rowOneWidths: [CGFloat] = [54, 48, 56, 44, 52]
    private let rowTwoWidths: [CGFloat] = [62, 50, 58]

    /// 根据已知标题视觉宽度估算 1～3 行占位高度；标题未就绪时默认 2 行。
    static func estimatedTitleLineCount(for title: String) -> Int {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return 2 }
        var units: Double = 0
        for scalar in trimmed.unicodeScalars {
            units += scalar.isASCII ? 0.54 : 1.0
        }
        if units <= 19.5 { return 1 }
        if units <= 39.5 { return 2 }
        return 3
    }

    private var clampedTitleLines: Int {
        min(max(titleLineCount, 1), 3)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(0..<clampedTitleLines, id: \.self) { index in
                        let isLast = index == clampedTitleLines - 1
                        if isLast && clampedTitleLines > 1 {
                            NeiroSkeletonBlock(cornerRadius: 6)
                                .frame(width: clampedTitleLines == 2 ? 210 : 175, height: 19)
                        } else if isLast {
                            NeiroSkeletonBlock(cornerRadius: 6)
                                .frame(width: 240, height: 19)
                        } else {
                            NeiroSkeletonBlock(cornerRadius: 6)
                                .frame(maxWidth: .infinity)
                                .frame(height: 19)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: 10) {
                    NeiroSkeletonBlock(cornerRadius: 4)
                        .frame(width: 60, height: 16)
                    NeiroSkeletonBlock(cornerRadius: 4)
                        .frame(width: 64, height: 16)
                    NeiroSkeletonBlock(cornerRadius: 4)
                        .frame(width: 50, height: 16)
                }
                .padding(.vertical, 3)

                HStack(spacing: 8) {
                    NeiroSkeletonBlock(cornerRadius: 4)
                        .frame(width: 104, height: 16)
                    NeiroSkeletonBlock(cornerRadius: 4)
                        .frame(width: 84, height: 16)
                }
                .padding(.vertical, 3)

                HStack(spacing: 7) {
                    NeiroSkeletonBlock(cornerRadius: 4)
                        .frame(width: 58, height: 15)
                    NeiroSkeletonBlock(cornerRadius: 4)
                        .frame(width: 44, height: 15)
                    NeiroSkeletonBlock(cornerRadius: 4)
                        .frame(width: 28, height: 15)
                    if showsLanguageSlots {
                        Rectangle()
                            .fill(NeiroTheme.hairline)
                            .frame(width: 1, height: 12)
                            .padding(.horizontal, 2)
                        HStack(spacing: 8) {
                            ForEach(0..<3, id: \.self) { _ in
                                NeiroSkeletonBlock(cornerRadius: 4)
                                    .frame(width: 28, height: 15)
                            }
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 1.5)

                if showsPersonalActionBar {
                    // 对齐 WorkDetailView externalPersonalActionBar（44pt 高三等分图标+文案栏），避免加载完结后标签与文件列表下移跳动。
                    HStack(spacing: 0) {
                        ForEach(0..<3, id: \.self) { index in
                            VStack(spacing: 4) {
                                NeiroSkeletonBlock(cornerRadius: 5)
                                    .frame(width: 18, height: 18)
                                    .frame(height: 20)
                                NeiroSkeletonBlock(cornerRadius: 3.5)
                                    .frame(width: index == 1 ? 30 : 28, height: 11)
                            }
                            .frame(maxWidth: .infinity)
                            .frame(minHeight: 44)
                            if index < 2 {
                                Divider().frame(height: 28)
                            }
                        }
                    }
                    .frame(minHeight: 44)
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 12)

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    ForEach(Array(rowOneWidths.enumerated()), id: \.offset) { _, width in
                        NeiroSkeletonBlock(cornerRadius: 8)
                            .frame(width: width, height: 26)
                    }
                }
                HStack(spacing: 8) {
                    ForEach(Array(rowTwoWidths.enumerated()), id: \.offset) { _, width in
                        NeiroSkeletonBlock(cornerRadius: 8)
                            .frame(width: width, height: 26)
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 6)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 纯平铺音轨来源（如 HentaiASMR）的文件区骨架：无面包屑、无分割线、无文件夹，直接展示音轨列表。
struct FlatTracksSkeleton: View {
    var count: Int = 5
    var horizontalPadding: CGFloat = 16

    var body: some View {
        VStack(spacing: 5) {
            ForEach(0..<count, id: \.self) { index in
                HStack(spacing: 10) {
                    NeiroSkeletonBlock(cornerRadius: 5)
                        .frame(width: 17, height: 17)
                        .frame(width: 22)

                    VStack(alignment: .leading, spacing: 2.5) {
                        NeiroSkeletonBlock(cornerRadius: 4)
                            .padding(.trailing, CGFloat((index % 3) * 28 + 24))
                            .frame(height: 14)
                        NeiroSkeletonBlock(cornerRadius: 3.5)
                            .frame(width: index.isMultiple(of: 2) ? 104 : 122, height: 10.5)
                    }

                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .frame(minHeight: 42, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .neiroCardSurface(cornerRadius: 9)
            }
        }
        .padding(.horizontal, horizontalPadding)
    }
}

/// 单主音轨 + 章节卡片结构（如 JASMR / ASMR18Fans / JapaneseASMR）的文件与章节同步骨架。
struct SingleTrackChaptersSkeleton: View {
    var chapterCount: Int = 5
    var trackHorizontalPadding: CGFloat = 36
    var chapterHorizontalPadding: CGFloat = 20

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                NeiroSkeletonBlock(cornerRadius: 5)
                    .frame(width: 17, height: 17)
                    .frame(width: 22)

                VStack(alignment: .leading, spacing: 2.5) {
                    NeiroSkeletonBlock(cornerRadius: 4)
                        .padding(.trailing, 34)
                        .frame(height: 14)
                    NeiroSkeletonBlock(cornerRadius: 3.5)
                        .frame(width: 92, height: 10.5)
                }

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .frame(minHeight: 42, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .neiroCardSurface(cornerRadius: 9)
            .padding(.horizontal, trackHorizontalPadding)

            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                        .fill(NeiroTheme.accentCrimson.opacity(0.45))
                        .frame(width: 3, height: 14)

                    NeiroSkeletonBlock(cornerRadius: 5)
                        .frame(width: 72, height: 20)

                    Spacer(minLength: 8)

                    NeiroSkeletonBlock(cornerRadius: 6)
                        .frame(width: 78, height: 22)
                }

                VStack(spacing: 8) {
                    ForEach(0..<chapterCount, id: \.self) { index in
                        HStack(alignment: .center, spacing: 12) {
                            NeiroSkeletonBlock(cornerRadius: 4)
                                .frame(width: 58, height: 14)
                            NeiroSkeletonBlock(cornerRadius: 4)
                                .padding(.trailing, CGFloat((index % 3) * 26 + 22))
                                .frame(height: 18)
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .neiroCardSurface(cornerRadius: 12)
                    }
                }
            }
            .padding(.horizontal, chapterHorizontalPadding)
            .padding(.top, 20)
        }
    }
}

/// 骨架占位与真实内容之间的纯透明度交叉淡入容器（200ms easeOut，无尺寸插值跳动）。
/// 首次呈现即处于非加载态（例如命中缓存）时零动画直接展示真实内容；开启「减弱动态效果」时自动跳过动画。
struct NeiroSkeletonCrossfade<Skeleton: View, Content: View>: View {
    let isLoading: Bool
    @ViewBuilder let skeleton: () -> Skeleton
    @ViewBuilder let content: () -> Content

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var contentOpacity: Double
    @State private var skeletonOpacity: Double
    @State private var keepSkeletonMounted: Bool
    @State private var cleanupTask: Task<Void, Never>?

    init(
        isLoading: Bool,
        @ViewBuilder skeleton: @escaping () -> Skeleton,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.isLoading = isLoading
        self.skeleton = skeleton
        self.content = content
        _contentOpacity = State(initialValue: isLoading ? 0 : 1)
        _skeletonOpacity = State(initialValue: isLoading ? 1 : 0)
        _keepSkeletonMounted = State(initialValue: isLoading)
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            if isLoading {
                VStack(spacing: 0) {
                    skeleton()
                }
                .allowsHitTesting(false)
            } else {
                VStack(spacing: 0) {
                    content()
                }
                .opacity(reduceMotion ? 1 : contentOpacity)
                .overlay(alignment: .topLeading) {
                    if !reduceMotion && keepSkeletonMounted {
                        Color.clear
                            .overlay(alignment: .topLeading) {
                                VStack(spacing: 0) {
                                    skeleton()
                                }
                                .opacity(skeletonOpacity)
                            }
                            .clipped()
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
            }
        }
        .onChange(of: isLoading) { _, nowLoading in
            cleanupTask?.cancel()
            cleanupTask = nil
            if reduceMotion {
                keepSkeletonMounted = nowLoading
                skeletonOpacity = nowLoading ? 1 : 0
                contentOpacity = nowLoading ? 0 : 1
            } else if nowLoading {
                keepSkeletonMounted = true
                skeletonOpacity = 1
                contentOpacity = 0
            } else {
                keepSkeletonMounted = true
                withAnimation(.easeOut(duration: 0.20)) {
                    contentOpacity = 1
                    skeletonOpacity = 0
                }
                cleanupTask = Task {
                    try? await Task.sleep(nanoseconds: 220_000_000)
                    guard !Task.isCancelled, !isLoading else { return }
                    keepSkeletonMounted = false
                }
            }
        }
        .onDisappear {
            cleanupTask?.cancel()
            cleanupTask = nil
            if !isLoading {
                keepSkeletonMounted = false
                skeletonOpacity = 0
                contentOpacity = 1
            }
        }
    }
}
