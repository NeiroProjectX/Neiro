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
    let featuredSourceID: String?
    let fallbackSiteCode: String?

    init(durationSeconds: Double, workCount: Int, trackCount: Int,
                activeDayCount: Int, coverURL: URL? = nil,
                featuredWorkID: Int? = nil,
                featuredTitle: String? = nil,
                featuredCircle: String? = nil,
                featuredSourceID: String? = nil,
                fallbackSiteCode: String? = nil) {
        self.durationSeconds = durationSeconds
        self.workCount = workCount
        self.trackCount = trackCount
        self.activeDayCount = activeDayCount
        self.coverURL = coverURL
        self.featuredWorkID = featuredWorkID
        self.featuredTitle = featuredTitle
        self.featuredCircle = featuredCircle
        self.featuredSourceID = featuredSourceID
        self.fallbackSiteCode = fallbackSiteCode
    }
}

/// 摘要面板的尺寸与内嵌区域。
enum HeroPanelLayout {
    // MARK: - 外层
    static let outerCornerRadius: CGFloat = 12

    // MARK: - 内嵌
    static let contentInset: CGFloat = 8
    static let horizontalMinWidth: CGFloat = 320
    static let heroMinHeight: CGFloat = 168

    // MARK: - 封面
    static let coverRatio: CGFloat = 0.46
    static let coverCornerRadius: CGFloat = 6
    static let coverDimmingOpacity: Double = 0.4
    static let coverBlendWidth: CGFloat = 80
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
    @Environment(\.colorScheme) private var colorScheme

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
        // 内容先裁切，卡片轮廓保持完整并统一整页卡片质感。
        .clipShape(RoundedRectangle(cornerRadius: HeroPanelLayout.outerCornerRadius, style: .continuous))
        .neiroCardSurface(cornerRadius: HeroPanelLayout.outerCornerRadius)
        .accessibilityElement(children: .contain)
    }

    // MARK: - 加载

    private var loadingLayer: some View {
        SummaryHorizontalLayout(minimumHeight: heroMinHeight) {
            NeiroSkeletonBlock(cornerRadius: HeroPanelLayout.coverCornerRadius)
                .mask(horizontalArtworkFade)
                .mask(verticalArtworkFade)

            VStack(spacing: 10) {
                NeiroSkeletonBlock(cornerRadius: 4)
                    .frame(height: 13)
                Spacer(minLength: 4)
                VStack(spacing: 6) {
                    NeiroSkeletonBlock(cornerRadius: 4)
                        .frame(width: 48, height: 10)
                    NeiroSkeletonBlock(cornerRadius: 6)
                        .frame(width: 92, height: 30)
                }
                Spacer(minLength: 4)
                VStack(spacing: 8) {
                    Rectangle()
                        .fill(NeiroTheme.hairline)
                        .frame(height: 0.5)
                    HStack(spacing: 8) {
                        ForEach(0..<3, id: \.self) { _ in
                            VStack(spacing: 4) {
                                NeiroSkeletonBlock(cornerRadius: 4)
                                    .frame(width: 34, height: 18)
                                NeiroSkeletonBlock(cornerRadius: 3)
                                    .frame(width: 30, height: 9)
                            }
                            .frame(maxWidth: .infinity)
                        }
                    }
                }
            }
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - 空结果

    private var emptyLayer: some View {
        VStack(spacing: 8) {
            Text("暂无收听记录")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(NeiroTheme.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
            VStack(spacing: 2) {
                Text("收听时长")
                    .font(.caption2)
                    .foregroundStyle(NeiroTheme.textTertiary)
                heroDurationView(seconds: 0, numberSize: 30, unitSize: 17)
            }
            Rectangle()
                .fill(NeiroTheme.hairline)
                .frame(height: 0.5)
            secondaryMetricsRow(works: "0", tracks: "0", days: "0")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 16)
        .padding(.vertical, HeroPanelLayout.contentInset)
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
                if dynamicTypeSize < .xLarge {
                    horizontalHero
                        .frame(minWidth: HeroPanelLayout.horizontalMinWidth)
                }
                verticalHero
            }
        }
    }

    /// 封面保留左侧主体清晰度，仅在右端向右侧排版区域平缓渐隐。
    @ViewBuilder
    private var horizontalHero: some View {
        SummaryHorizontalLayout(minimumHeight: heroMinHeight) {
            RemoteImage(
                url: snapshot.coverURL,
                contentMode: .fill,
                targetPointSize: HeroPanelLayout.coverTargetPointSize,
                fallbackImage: featuredFallbackArtwork,
                showsFailureSymbol: false
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            .overlay(colorScheme == .dark ? Color.black.opacity(0.14) : Color.clear)
            .mask(horizontalArtworkFade)
            .mask(verticalArtworkFade)

            rightColumn
        }
    }

    private var horizontalArtworkFade: some View {
        LinearGradient(stops: [
            .init(color: .clear, location: 0),
            .init(color: .black, location: 0.04),
            .init(color: .black.opacity(0.96), location: 0.48),
            .init(color: .black.opacity(0.62), location: 0.70),
            .init(color: .black.opacity(0.20), location: 0.86),
            .init(color: .clear, location: 1)
        ], startPoint: .leading, endPoint: .trailing)
    }

    /// 辅助字号保留纵向布局，封面下缘渐隐至信息区。
    @ViewBuilder
    private var verticalHero: some View {
        VStack(spacing: 12) {
            RemoteImage(
                url: snapshot.coverURL,
                contentMode: .fill,
                targetPointSize: HeroPanelLayout.coverTargetPointSize,
                fallbackImage: featuredFallbackArtwork,
                showsFailureSymbol: false
            )
            .frame(maxWidth: .infinity)
            .frame(height: HeroPanelLayout.verticalCoverHeight)
            .overlay(colorScheme == .dark ? Color.black.opacity(0.16) : Color.clear)
            .clipped()
            .mask(verticalArtworkFade)

            rightColumn
        }
        .padding(HeroPanelLayout.contentInset)
    }

    @ViewBuilder
    var rightColumn: some View {
        VStack(spacing: 8) {
            VStack(spacing: 8) {
                featuredHeader
                VStack(spacing: 2) {
                    Text("收听时长")
                        .font(.caption2)
                        .foregroundStyle(NeiroTheme.textTertiary)
                    heroDurationView(seconds: snapshot.durationSeconds, numberSize: 34, unitSize: 19)
                }
            }
            Spacer(minLength: 2)
            VStack(spacing: 8) {
                Rectangle()
                    .fill(NeiroTheme.hairline)
                    .frame(height: 0.5)
                secondaryMetricsRow(
                    works: "\(snapshot.workCount)",
                    tracks: "\(snapshot.trackCount)",
                    days: "\(snapshot.activeDayCount)"
                )
            }
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity)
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

    private var resolvedFeaturedSourceCode: String? {
        if let raw = snapshot.featuredSourceID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            return raw
        }
        if let workID = snapshot.featuredWorkID {
            if workID < 0 {
                let title = snapshot.featuredTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return title.isEmpty ? nil : title
            }
            return ContinueListeningSection.formattedSourceCode(
                workID: workID,
                sourceID: "",
                fallbackTitle: snapshot.featuredTitle ?? ""
            )
        }
        return nil
    }

    private var featuredFallbackArtwork: UIImage? {
        guard snapshot.coverURL == nil else { return nil }
        if let siteCode = snapshot.fallbackSiteCode, !siteCode.isEmpty {
            return ExternalFallbackArtwork.image(forSiteCode: siteCode)
        }
        if (snapshot.featuredWorkID ?? 0) < 0 {
            return ExternalFallbackArtwork.selfHostedDirectoryFallbackImage(
                serverID: SelfHostedServerStore.shared.activeServer?.id
            )
        }
        return nil
    }

    @ViewBuilder
    private var featuredHeader: some View {
        if let sourceCode = resolvedFeaturedSourceCode {
            Text(verbatim: sourceCode)
                .font(.system(.subheadline, design: .monospaced).weight(.semibold))
                .foregroundStyle(NeiroTheme.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.72)
                .frame(maxWidth: .infinity, alignment: .center)
        }
    }

    private func heroDurationView(seconds: Double, numberSize: CGFloat, unitSize: CGFloat) -> some View {
        let parts = Self.localizedDurationParts(seconds)
        return HStack(alignment: .firstTextBaseline, spacing: parts.needsSpace ? 4 : 2) {
            Text(verbatim: parts.value)
                .font(.system(size: numberSize, weight: .bold, design: .rounded).monospacedDigit())
                .foregroundStyle(NeiroTheme.textPrimary)
            Text(verbatim: parts.unit)
                .font(.system(size: unitSize, weight: .semibold, design: .rounded))
                .foregroundStyle(NeiroTheme.textSecondary)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.72)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(parts.value)\(parts.needsSpace ? " " : "")\(parts.unit)")
    }

    private func secondaryMetricsRow(works: String, tracks: String, days: String) -> some View {
        HStack(spacing: 4) {
            secondaryMetricItem(title: "作品数", value: works)
            secondaryMetricItem(title: "音轨数", value: tracks)
            secondaryMetricItem(title: "活跃日", value: days)
        }
    }

    private func secondaryMetricItem(title: String, value: String) -> some View {
        VStack(spacing: 3) {
            Text(value.neiroLocalized)
                .font(.system(size: 20, weight: .bold, design: .rounded).monospacedDigit())
                .foregroundStyle(NeiroTheme.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Text(title.neiroLocalized)
                .font(.caption2)
                .foregroundStyle(NeiroTheme.textTertiary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title.neiroLocalized) \(value.neiroLocalized)")
    }

    // MARK: - 格式化

    /// 不足 1 小时展示分钟；满 1 小时起一律换算为纯小时，与账户总时长统一口径。
    static func durationString(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else {
            return "0m"
        }
        if seconds < 3600 {
            return "\(Int(seconds / 60))m"
        }
        let roundedHours = ((seconds / 3600.0) * 10).rounded() / 10
        if roundedHours.truncatingRemainder(dividingBy: 1) == 0 {
            return "\(Int(roundedHours))h"
        }
        return String(format: "%.1fh", roundedHours)
    }

    /// 统计主卡拆分数字与单位（用于大字号数值配收敛字号单位）。
    static func localizedDurationParts(_ seconds: Double) -> (value: String, unit: String, needsSpace: Bool) {
        let minUnit = NeiroLocalization.string("分")
        let hrUnit = NeiroLocalization.string("时")
        guard seconds.isFinite, seconds > 0 else {
            return ("0", minUnit, minUnit.first?.isASCII == true)
        }
        if seconds < 3600 {
            let mins = Int64(seconds / 60)
            return ("\(mins)", minUnit, minUnit.first?.isASCII == true)
        }
        let roundedHours = ((seconds / 3600.0) * 10).rounded() / 10
        let value = roundedHours.truncatingRemainder(dividingBy: 1) == 0
            ? "\(Int64(roundedHours))"
            : String(format: "%.1f", roundedHours)
        return (value, hrUnit, hrUnit.first?.isASCII == true)
    }

    /// 统计页面本地化紧凑时长：不足 1 小时按当前语言显示分钟（如 `45分`），满 1 小时展示小时（如 `1.2时` / `14时`）。
    static func localizedCompactDuration(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else {
            return String(format: NeiroLocalization.string("%lld分"), Int64(0))
        }
        if seconds < 3600 {
            return String(format: NeiroLocalization.string("%lld分"), Int64(seconds / 60))
        }
        let roundedHours = ((seconds / 3600.0) * 10).rounded() / 10
        if roundedHours.truncatingRemainder(dividingBy: 1) == 0 {
            return String(format: NeiroLocalization.string("%lld时"), Int64(roundedHours))
        }
        return String(format: NeiroLocalization.string("%.1f时"), roundedHours)
    }
}

struct SummaryMetricCell: View {
    let title: String
    let value: String
    var systemImage: String = ""

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .body) private var scaledCellHeight: CGFloat = HeroPanelLayout.cellMinHeight

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title.neiroLocalized)
                .font(.caption.weight(.medium))
                .foregroundStyle(NeiroTheme.textSecondary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
            Text(value.neiroLocalized)
                .font(.title3.weight(.bold).monospacedDigit())
                .foregroundStyle(NeiroTheme.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.72)
        }
        .frame(
            maxWidth: .infinity,
            minHeight: scaledCellHeight,
            maxHeight: dynamicTypeSize.isAccessibilitySize ? nil : scaledCellHeight,
            alignment: .leading
        )
        .padding(.horizontal, 10)
        .padding(.vertical, HeroPanelLayout.cellPadding)
        .background(NeiroTheme.surface.opacity(0.72),
                    in: RoundedRectangle(cornerRadius: HeroPanelLayout.cellCornerRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: HeroPanelLayout.cellCornerRadius, style: .continuous)
                .strokeBorder(NeiroTheme.hairline, lineWidth: 0.7)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title) \(value)")
    }
}
