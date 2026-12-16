import SwiftUI

/// 交互预设：集中管理首页默认浏览条件、卡片标签密度及系统交互偏好。
struct InteractionPreferencesView: View {
    @AppStorage(InteractionPreferencesKeys.defaultHomeFeed)
    private var storedFeed = HomeFeed.latest.rawValue
    @AppStorage(InteractionPreferencesKeys.defaultHomeOrder)
    private var storedOrder = WorkOrder.createdAt.rawValue
    @AppStorage(InteractionPreferencesKeys.defaultHomeSort)
    private var storedSort = WorkSort.desc.rawValue
    @AppStorage(InteractionPreferencesKeys.defaultHomePageSize)
    private var defaultPageSize = 20
    @AppStorage(InteractionPreferencesKeys.cardTagDensity)
    private var storedTagDensity = CardDensity.detail.rawValue
    @AppStorage(InteractionPreferencesKeys.listCoverEffect)
    private var storedCoverEffect = ListCoverEffect.standard.rawValue
    @AppStorage(InteractionPreferencesKeys.defaultSubtitleOnly)
    private var defaultSubtitleOnly = false
    @AppStorage(InteractionPreferencesKeys.hapticFeedbackEnabled)
    private var hapticFeedbackEnabled = true
    @AppStorage(InteractionPreferencesKeys.keepScreenAwakeDuringPlayback)
    private var keepScreenAwake = true
    @AppStorage(InteractionPreferencesKeys.recordSearchHistory)
    private var recordSearchHistory = true
    @AppStorage(InteractionPreferencesKeys.launchSplashEnabled)
    private var launchSplashEnabled = true
    @AppStorage(InteractionPreferencesKeys.playerArtworkZoomEnabled)
    private var playerArtworkZoomEnabled = true
    @AppStorage(LocalAudioSource.homeVisibilityStorageKey)
    private var showLocalAudioEntryOnHome = false
    @Environment(ExternalSourcesSettings.self) private var externalSettings: ExternalSourcesSettings?

    private var resolvedExternalSettings: ExternalSourcesSettings {
        externalSettings ?? .shared
    }

    @Environment(\.dismiss) private var dismiss

    private var availableFeeds: [HomeFeed] {
        showLocalAudioEntryOnHome ? HomeFeed.allCases : HomeFeed.onlineCases
    }

    private var selectedFeed: HomeFeed {
        let parsed = HomeFeed(rawValue: storedFeed) ?? .latest
        if parsed == .local && !showLocalAudioEntryOnHome {
            return .latest
        }
        return parsed
    }

    private var selectedOrder: WorkOrder {
        guard let parsed = WorkOrder(rawValue: storedOrder),
              WorkOrder.displayCases.contains(parsed) else {
            return .createdAt
        }
        return parsed
    }

    private var selectedSort: WorkSort {
        selectedOrder.normalizedSort(WorkSort(rawValue: storedSort) ?? .desc)
    }

    private var selectedDensity: CardDensity {
        CardDensity(rawValue: storedTagDensity) ?? .detail
    }

    private var selectedCoverEffect: ListCoverEffect {
        ListCoverEffect(rawValue: storedCoverEffect) ?? .standard
    }

    private let sortRows: [[WorkOrder]] = [
        [.id, .random, .rating, .dlCount],
        [.price, .reviewCount, .nsfw],
        [.userRating, .release, .createdAt]
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Color.clear.frame(height: TransparentHeaderStyle.secondary.slotHeight)

                homeDefaultsSection
                cardAndDisplaySection
                systemInteractionSection
            }
            .padding(.horizontal, 20)
            .miniPlayerContentPadding()
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize)
        .background(NeiroTheme.background, ignoresSafeAreaEdges: .bottom)
        .transparentHeader(.secondary, NeiroLocalization.string("交互预设")) { dismiss() }
        .onChange(of: keepScreenAwake) { _, _ in
            ScreenIdleTimerController.shared.refreshPreference()
        }
        .onChange(of: showLocalAudioEntryOnHome) { _, isVisible in
            if !isVisible && storedFeed == HomeFeed.local.rawValue {
                storedFeed = HomeFeed.latest.rawValue
            }
        }
    }

    // MARK: - 首页默认浏览

    private var homeDefaultsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("首页默认浏览")
            VStack(spacing: 0) {
                defaultFeedBlock
                Divider().padding(.horizontal, 14)
                defaultSortBlock
                Divider().padding(.horizontal, 14)
                defaultPageSizeBlock
            }
            .neiroCardSurface(cornerRadius: 12)
        }
    }

    // MARK: - 卡片与展示

    private var cardAndDisplaySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("卡片与展示")
            VStack(spacing: 0) {
                tagDensityRow
                Divider().padding(.horizontal, 14)
                listCoverEffectRow
                if resolvedExternalSettings.isEnabled {
                    Divider().padding(.horizontal, 14)
                    externalPlacementRow
                }
                Divider().padding(.horizontal, 14)
                toggleRow("默认只看带字幕", isOn: $defaultSubtitleOnly)
            }
            .neiroCardSurface(cornerRadius: 12)
        }
    }

    private var defaultFeedBlock: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("默认频道")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(NeiroTheme.textSecondary)
            HStack(spacing: 6) {
                ForEach(availableFeeds) { feed in
                    let isSelected = selectedFeed == feed
                    Button {
                        storedFeed = feed.rawValue
                    } label: {
                        Text(feed.label)
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .foregroundStyle(NeiroTheme.selectionForeground(isSelected))
                            .frame(maxWidth: .infinity)
                            .frame(height: 29)
                            .background(
                                NeiroTheme.selectionFill(isSelected),
                                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var defaultSortBlock: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("默认排序")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textSecondary)
                Spacer(minLength: 8)
                if selectedOrder.supportsDirection {
                    inlineDirectionToggle
                }
            }
            .frame(minHeight: 24)

            VStack(spacing: 6) {
                ForEach(sortRows.indices, id: \.self) { rowIndex in
                    HStack(spacing: 6) {
                        ForEach(sortRows[rowIndex]) { order in
                            let isSelected = selectedOrder == order
                            Button {
                                selectDefaultOrder(order)
                            } label: {
                                Text(LocalizedStringKey(order.menuLabel))
                                    .font(.caption.weight(.semibold))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.8)
                                    .foregroundStyle(NeiroTheme.selectionForeground(isSelected))
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 29)
                                    .background(
                                        NeiroTheme.selectionFill(isSelected),
                                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    )
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(isSelected ? .isSelected : [])
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var inlineDirectionToggle: some View {
        HStack(spacing: 2) {
            directionPill(
                title: selectedOrder == .nsfw ? "全年龄" : "降序",
                targetSort: selectedOrder == .nsfw ? .asc : .desc
            )
            directionPill(
                title: selectedOrder == .nsfw ? "成人向" : "升序",
                targetSort: selectedOrder == .nsfw ? .desc : .asc
            )
        }
        .padding(2)
        .background(NeiroTheme.controlFill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    private func directionPill(title: LocalizedStringKey, targetSort: WorkSort) -> some View {
        let isSelected = selectedSort == targetSort
        return Button {
            storedSort = targetSort.rawValue
        } label: {
            Text(title)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(isSelected ? Color.white : NeiroTheme.textTertiary)
                .padding(.horizontal, 8)
                .frame(height: 20)
                .background(
                    isSelected ? NeiroTheme.accentCrimson : Color.clear,
                    in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var defaultPageSizeBlock: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("默认每页数量")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(NeiroTheme.textSecondary)
            HStack(spacing: 5) {
                ForEach(InteractionPreferencesKeys.supportedPageSizes, id: \.self) { size in
                    let isSelected = defaultPageSize == size
                    Button {
                        defaultPageSize = size
                    } label: {
                        Text("\(size)")
                            .font(.caption2.monospacedDigit().weight(.semibold))
                            .foregroundStyle(NeiroTheme.selectionForeground(isSelected))
                            .frame(maxWidth: .infinity)
                            .frame(height: 26)
                            .background(
                                NeiroTheme.selectionFill(isSelected),
                                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var tagDensityRow: some View {
        segmentedRow("作品标签显示") {
            densityChip(title: "全量", density: .detail)
            densityChip(title: "精简", density: .compact)
        }
    }

    private var listCoverEffectRow: some View {
        segmentedRow("列表封面效果") {
            coverEffectChip(title: "常规", effect: .standard)
            coverEffectChip(title: "渐隐", effect: .fade)
        }
    }

    private func segmentedRow<Options: View>(_ title: LocalizedStringKey, @ViewBuilder options: () -> Options) -> some View {
        HStack(spacing: 10) {
            Text(title)
                .font(.body.weight(.semibold))
                .foregroundStyle(NeiroTheme.textPrimary)
            Spacer(minLength: 8)
            NeiroInlineSegmentTrack {
                options()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(minHeight: 44)
    }

    private func coverEffectChip(title: LocalizedStringKey, effect: ListCoverEffect) -> some View {
        let isSelected = selectedCoverEffect == effect
        return Button {
            storedCoverEffect = effect.rawValue
        } label: {
            Text(title)
                .neiroInlineSegmentChip(isSelected: isSelected)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func densityChip(title: LocalizedStringKey, density: CardDensity) -> some View {
        let isSelected = selectedDensity == density
        return Button {
            storedTagDensity = density.rawValue
        } label: {
            Text(title)
                .neiroInlineSegmentChip(isSelected: isSelected)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    // MARK: - 交互与系统

    private var systemInteractionSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("交互与系统")
            VStack(spacing: 0) {
                toggleRow("触感反馈", isOn: $hapticFeedbackEnabled)
                Divider().padding(.horizontal, 14)
                toggleRow("保持屏幕常亮", isOn: $keepScreenAwake)
                Divider().padding(.horizontal, 14)
                toggleRow("记录搜索历史", isOn: $recordSearchHistory)
                Divider().padding(.horizontal, 14)
                toggleRow("启动开屏动画", isOn: $launchSplashEnabled)
                Divider().padding(.horizontal, 14)
                toggleRow("播放器封面缩放", isOn: $playerArtworkZoomEnabled)
            }
            .neiroCardSurface(cornerRadius: 12)
        }
    }

    private var externalPlacementRow: some View {
        segmentedRow("外源网站入口") {
            ForEach(ExternalSourceEntryPlacement.allCases, id: \.self) { placement in
                let isSelected = resolvedExternalSettings.entryPlacement == placement
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        resolvedExternalSettings.setEntryPlacement(placement)
                    }
                } label: {
                    Text(LocalizedStringKey(placement.titleKey))
                        .neiroInlineSegmentChip(isSelected: isSelected)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
    }

    private func selectDefaultOrder(_ order: WorkOrder) {
        let prev = selectedOrder
        storedOrder = order.rawValue
        if prev != order {
            storedSort = order.sortOnSelection(from: selectedSort).rawValue
        }
    }

    private func toggleRow(_ title: LocalizedStringKey, isOn: Binding<Bool>) -> some View {
        Toggle(title, isOn: isOn)
            .toggleStyle(.switch)
            .tint(NeiroTheme.accentCrimson)
            .font(.body.weight(.semibold))
            .foregroundStyle(NeiroTheme.textPrimary)
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(minHeight: 44)
    }

    private func sectionTitle(_ key: LocalizedStringKey) -> some View {
        Text(key)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(NeiroTheme.textSecondary)
            .padding(.horizontal, 4)
    }
}
