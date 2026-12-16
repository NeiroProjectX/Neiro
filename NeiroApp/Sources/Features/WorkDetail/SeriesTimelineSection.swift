import SwiftUI

/// 同系列作品“剧情顺序时间轴”组件
struct SeriesTimelineSection: View {
    let group: SeriesTimelineGroup
    let coverURL: (Work.ID) -> URL?
    let onSelectWork: (Work) -> Void
    let onContextAction: ((Work, WorkContextAction) -> Void)?
    let favouriteLabel: ((Work) -> (title: String, image: String, disabled: Bool))?
    @AppStorage(InteractionPreferencesKeys.workCardLayoutMode) private var storedLayoutModeRaw = WorkCardLayoutMode.grid.rawValue
    @AppStorage(InteractionPreferencesKeys.cardTagDensity) private var storedDensityRaw = CardDensity.detail.rawValue
    @ScaledMetric(relativeTo: .footnote) private var preferredCardWidth: CGFloat = 184

    private var effectiveLayoutMode: WorkCardLayoutMode {
        WorkCardLayoutMode(rawValue: storedLayoutModeRaw) ?? .grid
    }

    private var effectiveListDensity: CardDensity {
        CardDensity(rawValue: storedDensityRaw) ?? .detail
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerRow
                .padding(.horizontal, 20)

            titleDecoration
                .padding(.top, 5)

            cardsScrollView
                .padding(.top, 10)
        }
        .padding(.top, 14)
        .padding(.bottom, 4)
    }

    // MARK: - 标题栏

    private var headerRow: some View {
        HStack(alignment: .center) {
            Text(NeiroLocalization.string("系列作品"))
                .font(.system(size: 17, weight: .bold))
                .foregroundStyle(NeiroTheme.textPrimary)

            Spacer()

            Text(String(format: NeiroLocalization.string("全 %d 部"), group.totalCount))
                .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                .foregroundStyle(NeiroTheme.textSecondary)
        }
    }

    // MARK: - 标题装饰

    private var titleDecoration: some View {
        HStack(spacing: 4) {
            Image(systemName: "sparkle")
                .font(.system(size: 12))
                .foregroundStyle(NeiroTheme.accentText)
            LinearGradient(
                colors: [NeiroTheme.accentCrimson, NeiroTheme.accentCrimson.opacity(0)],
                startPoint: .leading,
                endPoint: .trailing
            )
            .frame(width: 94, height: 2)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 20)
        .accessibilityHidden(true)
    }

    // MARK: - 水平滚动卡片流

    private var cardsScrollView: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: 16) {
                ForEach(group.items) { item in
                    WorkCard(
                        work: item.primaryWork,
                        coverURL: coverURL(item.primaryWork.id),
                        density: effectiveLayoutMode == .list ? effectiveListDensity : .compact,
                        layoutMode: effectiveLayoutMode,
                        onTap: { if !item.isCurrent { onSelectWork(item.primaryWork) } },
                        onContextAction: onContextAction,
                        favouriteLabel: favouriteLabel,
                        artworkTopLeading: AnyView(seriesBadge(item))
                    )
                    .containerRelativeFrame(.horizontal) { width, _ in
                        effectiveLayoutMode == .list
                            ? min(308, max(0, width - 56))
                            : min(preferredCardWidth, max(0, width - 40))
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 4)
        }
    }

    private func seriesBadge(_ item: SeriesTimelineItem) -> some View {
        Text(item.badgeText)
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(.white)
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
                item.isCurrent ? NeiroTheme.accentCrimson : NeiroTheme.mediaScrim,
                in: RoundedRectangle(cornerRadius: 5, style: .continuous)
            )
    }
}
