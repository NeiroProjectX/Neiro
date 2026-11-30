import SwiftUI

// MARK: - 摘要统计

/// 统计粒度选择器（日/周/月/年）。
enum SummaryGranularity: String, CaseIterable, Sendable, Equatable {
    case day, week, month, year

    var label: String {
        switch self {
        case .day: return "日"
        case .week: return "周"
        case .month: return "月"
        case .year: return "年"
        }
    }
}

/// 承载当前时间窗口的收听指标与代表作品，缺失元数据使用 nil。
struct ListeningSummarySnapshot: Sendable, Equatable {
    let durationSeconds: Double
    let workCount: Int
    let trackCount: Int
    let activeDayCount: Int
    let coverURL: URL?
    let featuredWorkID: Int?
    let featuredTitle: String?
    let featuredCircle: String?

    init(durationSeconds: Double, workCount: Int, trackCount: Int,
                activeDayCount: Int, coverURL: URL? = nil,
                featuredWorkID: Int? = nil,
                featuredTitle: String? = nil,
                featuredCircle: String? = nil) {
        self.durationSeconds = durationSeconds
        self.workCount = workCount
        self.trackCount = trackCount
        self.activeDayCount = activeDayCount
        self.coverURL = coverURL
        self.featuredWorkID = featuredWorkID
        self.featuredTitle = featuredTitle
        self.featuredCircle = featuredCircle
    }
}

/// 摘要面板的尺寸与内嵌区域。
enum HeroPanelLayout {
    // MARK: - 外层
    static let outerCornerRadius: CGFloat = 12

    // MARK: - 内嵌
    static let contentInset: CGFloat = 8
    static let horizontalMinWidth: CGFloat = 320
    static let heroMinHeight: CGFloat = 240

    // MARK: - 封面
    static let coverRatio: CGFloat = 0.46
    static let coverCornerRadius: CGFloat = 10
    static let coverDimmingOpacity: Double = 0.4
    static let coverBlendWidth: CGFloat = 64
    static let verticalCoverHeight: CGFloat = 96
    /// 保留高像素密度屏幕所需的封面清晰度。
    static let coverTargetPointSize = CGSize(width: 720, height: 720)

    // MARK: - 列
    static let columnSpacing: CGFloat = 8

    // MARK: - 指标格 2×2
    static let gridColumnCount = 2
    static let metricCount = 4
    static let gridSpacing: CGFloat = 6

    // MARK: - 单指标格
    static let cellMinHeight: CGFloat = 72
    static let cellPadding: CGFloat = 6
    static let cellCornerRadius: CGFloat = 8

    // MARK: - 区域布局

    /// 内容区域四周保留相同内边距。
    static func contentFrame(in containerSize: CGSize) -> CGRect {
        let inset = contentInset
        return CGRect(
            x: inset,
            y: inset,
            width: max(0, containerSize.width - inset * 2),
            height: max(0, containerSize.height - inset * 2)
        )
    }

    /// 按比例分配封面宽度，高度随内容区域。
    static func coverFrame(in containerSize: CGSize) -> CGRect {
        let content = contentFrame(in: containerSize)
        let coverWidth = max(0, (content.width - columnSpacing) * coverRatio)
        return CGRect(
            x: content.minX,
            y: content.minY,
            width: coverWidth,
            height: content.height
        )
    }

    /// 右列占用封面及列间距之外的剩余空间。
    static func rightColumnFrame(in containerSize: CGSize) -> CGRect {
        let content = contentFrame(in: containerSize)
        let cover = coverFrame(in: containerSize)
        let x = cover.maxX + columnSpacing
        return CGRect(
            x: x,
            y: content.minY,
            width: max(0, content.maxX - x),
            height: content.height
        )
    }

    /// 检查子区域及封面内边距是否位于面板内。
    static func allFramesContainedInOuterBounds(in containerSize: CGSize) -> Bool {
        let outer = CGRect(origin: .zero, size: containerSize)
        let content = contentFrame(in: containerSize)
        let cover = coverFrame(in: containerSize)
        let right = rightColumnFrame(in: containerSize)
        func contained(_ r: CGRect) -> Bool {
            outer.contains(r)
        }
        return contained(content) && contained(cover) && contained(right)
            && cover.minX >= contentInset
            && cover.minY >= contentInset
            && cover.maxX <= containerSize.width - contentInset
            && cover.maxY <= containerSize.height - contentInset
    }

    /// 无图背景沿用内容区域的内边距。
    static func insetBackgroundFrame(in containerSize: CGSize) -> CGRect {
        contentFrame(in: containerSize)
    }

    /// 检查背景是否严格内嵌于面板。
    static func insetBackgroundStrictlyInset(in containerSize: CGSize) -> Bool {
        let outer = CGRect(origin: .zero, size: containerSize)
        guard outer.width > 0, outer.height > 0 else { return false }
        let bg = insetBackgroundFrame(in: containerSize)
        return bg.minX >= contentInset
            && bg.minY >= contentInset
            && bg.maxX <= containerSize.width - contentInset
            && bg.maxY <= containerSize.height - contentInset
            && bg.width < outer.width
            && bg.height < outer.height
    }
}

/// 右列先按实际宽度测高，封面再跟随该高度；图片不能决定内容的可用高度。
struct SummaryHorizontalLayout: Layout {
    let minimumHeight: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let proposedWidth = proposal.width.flatMap { $0.isFinite ? $0 : nil }
        let width = max(HeroPanelLayout.horizontalMinWidth,
                        proposedWidth ?? HeroPanelLayout.horizontalMinWidth)
        let column = HeroPanelLayout.rightColumnFrame(in: CGSize(width: width, height: minimumHeight))
        let contentHeight = subviews[1].sizeThatFits(
            ProposedViewSize(width: column.width, height: nil)
        ).height
        return CGSize(width: width, height: max(minimumHeight,
                                               contentHeight + HeroPanelLayout.contentInset * 2))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let cover = HeroPanelLayout.coverFrame(in: bounds.size)
        let column = HeroPanelLayout.rightColumnFrame(in: bounds.size)
        let artworkWidth = min(HeroPanelLayout.contentFrame(in: bounds.size).width,
                               cover.width + HeroPanelLayout.coverBlendWidth)
        subviews[0].place(at: CGPoint(x: bounds.minX + cover.minX, y: bounds.minY + cover.minY),
                          anchor: .topLeading,
                          proposal: ProposedViewSize(width: artworkWidth, height: cover.height))
        subviews[1].place(at: CGPoint(x: bounds.minX + column.minX, y: bounds.minY + column.minY),
                          anchor: .topLeading,
                          proposal: ProposedViewSize(width: column.width, height: column.height))
    }
}

/// 辅助功能字号使用纵向布局，其余字号按可用宽度选择布局。
enum HeroLayoutRoute: Equatable, Sendable {
    case vertical
    case adaptiveHorizontalVertical

    static func route(isAccessibilitySize: Bool) -> HeroLayoutRoute {
        isAccessibilitySize ? .vertical : .adaptiveHorizontalVertical
    }
}

/// 展示当前窗口的代表作品与指标，共用最小高度并允许内容自然增高。
/// 空结果和失败状态不创建图片加载任务。
struct ListeningSummaryCards: View {
    /// 由加载状态决定展示内容，缺少封面不代表仍在加载。
    enum Phase: Equatable, Sendable {
        case loading, empty, content, error
    }

    let snapshot: ListeningSummarySnapshot
    let phase: Phase
    @Binding var granularity: SummaryGranularity
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @ScaledMetric(relativeTo: .body) private var heroMinHeight = HeroPanelLayout.heroMinHeight

    init(snapshot: ListeningSummarySnapshot,
                phase: Phase,
                granularity: Binding<SummaryGranularity>) {
        self.snapshot = snapshot
        self.phase = phase
        self._granularity = granularity
    }

    var body: some View {
        VStack(spacing: 8) {
            granularitySelector
            heroPanel
        }
        .frame(maxWidth: .infinity, alignment: .top)
    }

    // MARK: - 粒度选择器

    var granularitySelector: some View {
        HStack(spacing: 6) {
            ForEach(SummaryGranularity.allCases, id: \.self) { g in
                Button {
                    granularity = g
                } label: {
                    Text(g.label.neiroLocalized)
                        .neiroSelection(isSelected: granularity == g, compact: true)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(String(format: NeiroLocalization.string("%@粒度"),
                                           g.label.neiroLocalized))
                .accessibilityAddTraits(granularity == g ? .isSelected : [])
            }
        }
    }

    // MARK: - 摘要面板

    @ViewBuilder
    private var heroPanel: some View {
        ZStack {
            switch phase {
            case .loading:
                loadingLayer
            case .empty:
                emptyLayer
            case .error:
                errorLayer
            case .content:
                contentLayer
            }
        }
        .frame(maxWidth: .infinity)
        .frame(minHeight: heroMinHeight)
        // 内容先裁切，容器微光与浅色投影保持完整。
        .clipShape(RoundedRectangle(cornerRadius: HeroPanelLayout.outerCornerRadius))
        .neiroGlassSurface(cornerRadius: HeroPanelLayout.outerCornerRadius)
        .accessibilityElement(children: .contain)
    }

    // MARK: - 加载

    private var loadingLayer: some View {
        HStack(spacing: HeroPanelLayout.columnSpacing) {
            RoundedRectangle(cornerRadius: HeroPanelLayout.coverCornerRadius)
                .fill(Color.gray.opacity(0.18))
            VStack(alignment: .leading, spacing: 8) {
                RoundedRectangle(cornerRadius: 4).fill(Color.gray.opacity(0.18)).frame(height: 14)
                RoundedRectangle(cornerRadius: 4).fill(Color.gray.opacity(0.18)).frame(width: 120, height: 12)
                Spacer(minLength: 0)
                LazyVGrid(columns: Array(
                    repeating: GridItem(.flexible(), spacing: HeroPanelLayout.gridSpacing),
                    count: HeroPanelLayout.gridColumnCount
                ), spacing: HeroPanelLayout.gridSpacing) {
                    ForEach(0..<HeroPanelLayout.metricCount, id: \.self) { _ in
                        RoundedRectangle(cornerRadius: HeroPanelLayout.cellCornerRadius)
                            .fill(Color.gray.opacity(0.15))
                            .frame(minHeight: HeroPanelLayout.cellMinHeight)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(HeroPanelLayout.contentInset)
    }

    // MARK: - 空结果

    private var emptyLayer: some View {
        VStack(spacing: 10) {
            Image(systemName: "music.note")
                .font(.title)
                .foregroundStyle(NeiroTheme.textSecondary)
            Text("暂无收听记录")
                .font(.subheadline)
                .foregroundStyle(NeiroTheme.textSecondary)
            LazyVGrid(columns: Array(
                repeating: GridItem(.flexible(), spacing: HeroPanelLayout.gridSpacing),
                count: HeroPanelLayout.gridColumnCount
            ), spacing: HeroPanelLayout.gridSpacing) {
                SummaryMetricCell(title: "时长", value: "0m", systemImage: "clock")
                SummaryMetricCell(title: "作品数", value: "0", systemImage: "rectangle.stack")
                SummaryMetricCell(title: "音轨数", value: "0", systemImage: "music.note.list")
                SummaryMetricCell(title: "活跃天", value: "0", systemImage: "calendar")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(HeroPanelLayout.contentInset)
    }

    // MARK: - 加载失败

    private var errorLayer: some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle")
                .font(.title)
                .foregroundStyle(NeiroTheme.textSecondary)
            Text("统计加载失败")
                .font(.subheadline)
                .foregroundStyle(NeiroTheme.textSecondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(HeroPanelLayout.contentInset)
    }

    // MARK: - 统计内容

    /// 辅助功能字号直接使用可扩展的纵向布局，避免横向候选裁切文字。
    @ViewBuilder
    private var contentLayer: some View {
        switch HeroLayoutRoute.route(isAccessibilitySize: dynamicTypeSize.isAccessibilitySize) {
        case .vertical:
            verticalHero
        case .adaptiveHorizontalVertical:
            ViewThatFits(in: .horizontal) {
                horizontalHero
                    .frame(minWidth: HeroPanelLayout.horizontalMinWidth)
                verticalHero
            }
        }
    }

    /// 封面延伸至信息列下方，以透明度渐变衔接玻璃底板，内容列保持独立布局。
    @ViewBuilder
    private var horizontalHero: some View {
        SummaryHorizontalLayout(minimumHeight: heroMinHeight) {
            RemoteImage(
                url: snapshot.coverURL,
                contentMode: .fill,
                targetPointSize: HeroPanelLayout.coverTargetPointSize,
                loadingIndicatorOffset: CGSize(width: -HeroPanelLayout.coverBlendWidth / 2, height: 0)
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            .overlay(Color.black.opacity(HeroPanelLayout.coverDimmingOpacity))
            .mask {
                LinearGradient(stops: [
                    .init(color: .clear, location: 0),
                    .init(color: .black, location: 0.08),
                    .init(color: .black, location: 0.55),
                    .init(color: .black.opacity(0.85), location: 0.68),
                    .init(color: .black.opacity(0.45), location: 0.82),
                    .init(color: .black.opacity(0.1), location: 0.94),
                    .init(color: .clear, location: 1)
                ], startPoint: .leading, endPoint: .trailing)
            }
            .mask(verticalArtworkFade)

            rightColumn
        }
    }

    /// 辅助字号保留纵向布局，封面下缘渐隐至信息区。
    @ViewBuilder
    private var verticalHero: some View {
        VStack(spacing: HeroPanelLayout.columnSpacing) {
            RemoteImage(
                url: snapshot.coverURL,
                contentMode: .fill,
                targetPointSize: HeroPanelLayout.coverTargetPointSize
            )
            .frame(maxWidth: .infinity)
            .frame(height: HeroPanelLayout.verticalCoverHeight)
            .overlay(Color.black.opacity(HeroPanelLayout.coverDimmingOpacity))
            .clipped()
            .mask(verticalArtworkFade)

            featuredHeader
            metricGrid
        }
        .padding(HeroPanelLayout.contentInset)
    }

    @ViewBuilder
    var rightColumn: some View {
        VStack(alignment: .leading, spacing: 12) {
            featuredHeader
            metricGrid
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var verticalArtworkFade: some View {
        LinearGradient(stops: [
            .init(color: .clear, location: 0),
            .init(color: .black, location: 0.08),
            .init(color: .black, location: 0.82),
            .init(color: .clear, location: 1)
        ], startPoint: .top, endPoint: .bottom)
    }

    @ViewBuilder
    private var featuredHeader: some View {
        Text((snapshot.featuredTitle ?? "未知作品").neiroLocalized)
            .font(.body.weight(.semibold))
            .foregroundStyle(NeiroTheme.textPrimary)
            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var metricGrid: some View {
        LazyVGrid(columns: Array(
            repeating: GridItem(.flexible(), spacing: HeroPanelLayout.gridSpacing),
            count: HeroPanelLayout.gridColumnCount
        ), spacing: HeroPanelLayout.gridSpacing) {
            SummaryMetricCell(title: "时长", value: Self.durationString(snapshot.durationSeconds),
                       systemImage: "clock")
            SummaryMetricCell(title: "作品数", value: "\(snapshot.workCount)",
                       systemImage: "rectangle.stack")
            SummaryMetricCell(title: "音轨数", value: "\(snapshot.trackCount)",
                       systemImage: "music.note.list")
            SummaryMetricCell(title: "活跃天", value: "\(snapshot.activeDayCount)",
                       systemImage: "calendar")
        }
    }

    // MARK: - 格式化

    /// 时长文案使用紧凑英文缩写，确保 2×2 指标格单行等高展示。
    static func durationString(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else {
            return "0m"
        }
        let mins = Int(seconds / 60)
        if mins < 60 { return "\(mins)m" }
        let h = mins / 60
        let m = mins % 60
        if m == 0 { return "\(h)h" }
        return "\(h)h \(m)m"
    }
}

struct SummaryMetricCell: View {
    let title: String
    let value: String
    let systemImage: String

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .body) private var scaledCellHeight: CGFloat = HeroPanelLayout.cellMinHeight

    var body: some View {
        VStack(spacing: 4) {
            Image(systemName: systemImage)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(NeiroTheme.accentText)
                .accessibilityHidden(true)
            Text(value.neiroLocalized)
                .font(.title3.weight(.semibold).monospacedDigit())
                .foregroundStyle(NeiroTheme.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.72)
            Text(title.neiroLocalized)
                .font(.caption)
                .foregroundStyle(NeiroTheme.textSecondary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
        .multilineTextAlignment(.center)
        .frame(
            maxWidth: .infinity,
            minHeight: scaledCellHeight,
            maxHeight: dynamicTypeSize.isAccessibilitySize ? nil : scaledCellHeight,
            alignment: .center
        )
        .padding(HeroPanelLayout.cellPadding)
        .background(NeiroTheme.controlFill,
                    in: RoundedRectangle(cornerRadius: HeroPanelLayout.cellCornerRadius))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title) \(value)")
    }
}
