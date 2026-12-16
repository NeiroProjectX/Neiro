import SwiftUI


/// 展示相关作品预览与加载状态，数据和业务操作由宿主提供。
/// 刷新或失败时保留已有卡片。
struct RelatedWorksSection: View {
    /// 本区独立展示状态，与服务层状态解耦。
    enum State: Equatable {
        case idle
        case loading
        case loaded
        case error(String)
    }

    @Environment(BlocklistStore.self) private var blocklist
    @AppStorage(InteractionPreferencesKeys.workCardLayoutMode) private var storedLayoutModeRaw = WorkCardLayoutMode.grid.rawValue
    @AppStorage(InteractionPreferencesKeys.cardTagDensity) private var storedDensityRaw = CardDensity.detail.rawValue
    @ScaledMetric(relativeTo: .footnote) private var preferredCardWidth: CGFloat = 184

    private var effectiveLayoutMode: WorkCardLayoutMode {
        WorkCardLayoutMode(rawValue: storedLayoutModeRaw) ?? .grid
    }

    private var effectiveListDensity: CardDensity {
        CardDensity(rawValue: storedDensityRaw) ?? .detail
    }
    /// 本地化键字符串。供无障碍文本拼接与本地化转换使用。
    let titleKey: String
    private var title: LocalizedStringKey { LocalizedStringKey(titleKey) }
    /// 无障碍标签需要拼字符串，单独取译好的文本。
    private var localizedTitle: String { NeiroLocalization.string(titleKey) }
    /// 完整作品列表；组件内部只取前 8 项预览。
    let works: [Work]
    let coverURLs: [Work.ID: URL]
    let state: State
    /// 未提供分页状态时，用服务端总数推断是否还有更多作品。
    let totalCount: Int?
    /// 服务端分页状态优先于本地预览数量，避免只持有一页数据时误判已到末尾。
    let hasMore: Bool?
    let onTap: ((Work) -> Void)?
    /// 透传作品操作；未提供回调时仍保留本地屏蔽入口。
    let onContextAction: ((Work, WorkContextAction) -> Void)?
    let favouriteLabel: ((Work) -> (title: String, image: String, disabled: Bool))?
    let onMore: (() -> Void)?
    let onRetry: (() -> Void)?

    init(
        title: String,
        works: [Work],
        coverURLs: [Work.ID: URL],
        state: State,
        totalCount: Int? = nil,
        hasMore: Bool? = nil,
        onTap: ((Work) -> Void)? = nil,
        onContextAction: ((Work, WorkContextAction) -> Void)? = nil,
        favouriteLabel: ((Work) -> (title: String, image: String, disabled: Bool))? = nil,
        onMore: (() -> Void)? = nil,
        onRetry: (() -> Void)? = nil
    ) {
        self.titleKey = title
        self.works = works
        self.coverURLs = coverURLs
        self.state = state
        self.totalCount = totalCount
        self.hasMore = hasMore
        self.onTap = onTap
        self.onContextAction = onContextAction
        self.favouriteLabel = favouriteLabel
        self.onMore = onMore
        self.onRetry = onRetry
    }

    var body: some View {
        if state == .loaded && works.isEmpty {
            EmptyView()
        } else if works.isEmpty && state == .idle {
            EmptyView()
        } else {
            VStack(alignment: .leading, spacing: 0) {
                titleLabel
                titleDecoration
                    .padding(.top, 5)
                NeiroSkeletonCrossfade(isLoading: works.isEmpty && state == .loading) {
                    RelatedWorksRowSkeleton()
                } content: {
                    content
                }
                .padding(.top, 7)
            }
            .padding(.top, 14)
            .padding(.bottom, 4)
        }
    }

    // MARK: - 标题

    private var titleLabel: some View {
        let unblockedCount = blocklist.filter(works).count
        let hiddenCount = works.count - unblockedCount
        let isRevealed = blocklist.temporarilyRevealsBlocked
        let displayTotal = (totalCount ?? 0) > 0 ? totalCount : (works.isEmpty ? nil : works.count)
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title)
                .font(.system(size: 17, weight: .bold))
                .foregroundStyle(NeiroTheme.textPrimary)
            Spacer(minLength: 4)
            if displayTotal != nil || hiddenCount > 0 {
                HStack(spacing: 4) {
                    if let displayTotal, displayTotal > 0 {
                        Text("\(displayTotal) 部")
                            .foregroundStyle(NeiroTheme.textSecondary)
                    }
                    if let displayTotal, displayTotal > 0, hiddenCount > 0 {
                        Text("·")
                    }
                    if hiddenCount > 0 {
                        Text(isRevealed ? "已显示 \(hiddenCount) 部" : "已隐藏 \(hiddenCount) 部")
                    }
                }
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(NeiroTheme.textTertiary)
                .lineLimit(1)
            }
        }
        .padding(.horizontal, 20)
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

    // MARK: - 内容状态

    @ViewBuilder
    private var content: some View {
        let unblockedWorks = blocklist.filter(works)
        let visibleWorks = blocklist.visibleWorks(in: works)
        let previewWorks = Array(visibleWorks.prefix(8))
        let hasWorks = !previewWorks.isEmpty
        let shouldShowMore = computeHasMore(previewCount: previewWorks.count)

        if hasWorks {
            cardsRow(previewWorks: previewWorks, hasMore: shouldShowMore)
            if case .error(let msg) = state {
                errorBanner(msg)
            }
        } else {
            if !works.isEmpty, unblockedWorks.isEmpty, !blocklist.temporarilyRevealsBlocked {
                Text("当前作品均已被屏蔽")
                    .font(.system(size: 11))
                    .foregroundStyle(NeiroTheme.textTertiary)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 6)
            }
            if shouldShowMore, onMore != nil { moreButton }
            switch state {
            case .error(let msg):
                errorBanner(msg)
            case .idle, .loading, .loaded:
                EmptyView()
            }
        }
    }

    private func computeHasMore(previewCount: Int) -> Bool {
        if let more = hasMore {
            return more
        }
        if let total = totalCount, total > previewCount {
            return true
        }
        return works.count > previewCount
    }

    // MARK: - 卡片与更多入口

    @ViewBuilder
    private func cardsRow(previewWorks: [Work], hasMore: Bool) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: 16) {
                ForEach(previewWorks) { work in
                    WorkCard(
                        work: work,
                        coverURL: coverURLs[work.id],
                        density: effectiveLayoutMode == .list ? effectiveListDensity : .compact,
                        layoutMode: effectiveLayoutMode,
                        onTap: { onTap?(work) },
                        onContextAction: onContextAction,
                        favouriteLabel: favouriteLabel,
                        appliesBlocklistBadge: true
                    )
                    .containerRelativeFrame(.horizontal) { width, _ in
                        effectiveLayoutMode == .list
                            ? min(308, max(0, width - 56))
                            : min(preferredCardWidth, max(0, width - 40))
                    }
                }
                if hasMore, onMore != nil {
                    moreButton
                }
            }
            .padding(.horizontal, 20)
        }
    }

    @ViewBuilder
    private var moreButton: some View {
        Button {
            onMore?()
        } label: {
            Group {
                if effectiveLayoutMode == .list {
                    VStack(spacing: 8) {
                        Image(systemName: "chevron.right.circle.fill")
                            .font(.system(size: 28))
                            .foregroundStyle(NeiroTheme.textSecondary)
                        Text("查看更多")
                            .font(.caption)
                            .foregroundStyle(NeiroTheme.textSecondary)
                    }
                    .frame(width: 96, height: 92)
                    .background(Color.clear)
                } else {
                    VStack(spacing: 8) {
                        Image(systemName: "chevron.right.circle.fill")
                            .font(.system(size: 28))
                            .foregroundStyle(NeiroTheme.textSecondary)
                        Text("查看更多")
                            .font(.caption)
                            .foregroundStyle(NeiroTheme.textSecondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .aspectRatio(4.0 / 3.0, contentMode: .fit)
                    .containerRelativeFrame(.horizontal) { width, _ in
                        min(preferredCardWidth, max(0, width - 40))
                    }
                    .background(Color.clear)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(String(format: NeiroLocalization.string("查看更多 %@"), localizedTitle))
    }

    // MARK: - 错误状态

    private func errorBanner(_ msg: String) -> some View {
        HStack(spacing: 8) {
            Text(LocalizedStringKey(msg))
                .font(.footnote)
                .foregroundStyle(NeiroTheme.textTertiary)
                .lineLimit(1)
            Spacer(minLength: 4)
            Button("重试") {
                onRetry?()
            }
            .buttonStyle(NeiroTextActionStyle(font: .footnote.weight(.semibold)))
            .disabled(onRetry == nil)
        }
        .padding(.horizontal, 20)
    }
}
