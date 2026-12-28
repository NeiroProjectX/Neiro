import SwiftUI
import UIKit


private struct WeakDashedUnderlineShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let y = rect.maxY - 0.5
        path.move(to: CGPoint(x: rect.minX, y: y))
        path.addLine(to: CGPoint(x: rect.maxX, y: y))
        return path
    }
}

/// 为弱相关标签绘制点状下划线，与普通标签区分。
struct WeakTagUnderlineModifier: ViewModifier {
    let isActive: Bool
    let color: Color
    let horizontalPadding: CGFloat

    func body(content: Content) -> some View {
        if isActive {
            content.overlay(alignment: .bottom) {
                WeakDashedUnderlineShape()
                    .stroke(color.opacity(0.6), style: StrokeStyle(lineWidth: 1, dash: [1.5, 2]))
                    .frame(height: 1)
                    .padding(.horizontal, horizontalPadding)
                    .padding(.bottom, 1)
            }
        } else {
            content
        }
    }
}

extension View {
    func weakDottedUnderline(
        isActive: Bool,
        color: Color,
        horizontalPadding: CGFloat = 3
    ) -> some View {
        modifier(WeakTagUnderlineModifier(
            isActive: isActive,
            color: color,
            horizontalPadding: horizontalPadding
        ))
    }
}


/// 屏蔽始终可用，其余业务操作由宿主提供。
/// 由宿主注入权威收藏状态的文案、图标与禁用态。
private struct WorkCardContextMenuModifier: ViewModifier {
    let work: Work
    let coverURL: URL?
    let callback: ((Work, WorkContextAction) -> Void)?
    var favouriteLabel: ((Work) -> (title: String, image: String, disabled: Bool))? = nil
    var onRefreshMetadata: ((Work) -> Void)? = nil
    var onRefreshMainSiteWork: (() -> Void)? = nil
    var onRematchLocalWork: ((Work) -> Void)? = nil
    var onRemoveLocalWork: ((Work) -> Void)? = nil
    var onRemoveFromPlaylist: ((Work) -> Void)? = nil
    var artworkBottomLeading: AnyView? = nil
    var artworkTopLeading: AnyView? = nil
    var cornerSourceCode: String? = nil
    var coverImage: RemoteImageSeed? = nil
    var coverReloadToken: Int = 0
    var hidesSourceBadgeInCard: Bool = false
    var appliesBlocklistBadge: Bool = false
    @Environment(BlocklistStore.self) private var blocklist
    @Environment(UserReviewService.self) private var review: UserReviewService?
    @Environment(WorkPlaylistMembershipService.self) private var playlistMembership: WorkPlaylistMembershipService?
    @Environment(\.isDetachedCrossSiteOrigin) private var isDetachedOrigin
    @State private var blockError: String?
    @State private var isPresented = false

    func body(content: Content) -> some View {
        content
            .buttonStyle(WorkCardActivationStyle(onLongPress: { isPresented = true }))
            .neiroCompactPopover(isPresented: $isPresented,
                                 preview: isPresented ? AnyView(menuPreview) : nil,
                                 presentationStyle: .work,
                                 appearance: .compactActions) {
                if isPresented {
                    menuButtons
                }
            }
            .accessibilityAction(named: Text("更多操作")) { isPresented = true }
            .floatingConfirmation(
                "屏蔽失败",
                isPresented: Binding(
                    get: { blockError != nil },
                    set: { if !$0 { blockError = nil } }
                ),
                message: blockError ?? "",
                confirmTitle: "好",
                cancelTitle: ""
            ) {}
    }

    private var menuPreview: some View {
        WorkCardContent(work: work, coverURL: coverURL, density: .detail,
                        artworkBottomLeading: artworkBottomLeading, artworkTopLeading: artworkTopLeading,
                        cornerSourceCode: cornerSourceCode,
                        showsFullTitle: true, initialCoverImage: coverImage,
                        coverReloadToken: coverReloadToken, isMenuPreview: true,
                        hidesSourceBadgeInCard: hidesSourceBadgeInCard,
                        appliesBlocklistBadge: appliesBlocklistBadge)
            .padding(10)
            .frame(maxWidth: 320, alignment: .leading)
    }

    private var availableActions: [WorkContextAction] {
        if let mount = work.sourceMount {
            if ExternalSourceID.isDirectoryProvider(providerID: mount.providerID) {
                return [.copyTitle, .copyRJ]
            }
            return [.favourite, .mark, .addToPlaylist, .copyTitle, .copyRJ]
        }
        if isDetachedOrigin {
            return [.copyTitle, .copyRJ]
        }
        return WorkContextAction.allCases
    }

    @ViewBuilder
    private var menuButtons: some View {
        if work.isLocalImported {
            NeiroMenuButton("复制标题", systemImage: "doc.on.doc", trailingImage: true) {
                callback?(work, .copyTitle)
            }
            if work.hasFormalCatalogIdentity {
                Divider()
                NeiroMenuButton(LocalizedStringKey(work.catalogCopyTitleKey), systemImage: "number", trailingImage: true) {
                    callback?(work, .copyRJ)
                }
            }
            if let onRefreshMetadata {
                Divider()
                NeiroMenuButton("刷新作品", systemImage: "arrow.2.circlepath", trailingImage: true) {
                    onRefreshMetadata(work)
                }
            }
            if let onRematchLocalWork {
                Divider()
                NeiroMenuButton("重新匹配", systemImage: "text.magnifyingglass", trailingImage: true) {
                    onRematchLocalWork(work)
                }
            }
            if let onRemoveLocalWork {
                Divider()
                NeiroMenuButton("移除作品", systemImage: "trash", role: .destructive, trailingImage: true) {
                    onRemoveLocalWork(work)
                }
            }
        } else {
            if let callback {
                let currentProgress = work.resolvedMarkedProgress(review: review)
                ForEach(availableActions, id: \.self) { action in
                    let favourite = action == .favourite ? favouriteLabel?(work) : nil
                    let isJoinedPlaylist = (action == .addToPlaylist) && (onRemoveFromPlaylist != nil || isWorkInAnyPlaylist)
                    let actionTitle: String = switch action {
                    case .copyRJ:
                        work.catalogCopyTitleKey
                    case .addToPlaylist:
                        isJoinedPlaylist ? "已加入播放列表" : action.title
                    case .mark:
                        currentProgress?.workMenuLocalizationKey ?? action.title
                    case .favourite, .copyTitle:
                        action.title
                    }
                    let actionImage: String = if isJoinedPlaylist {
                        "rectangle.stack.fill"
                    } else if let favourite {
                        favourite.image
                    } else if action == .mark, let currentProgress {
                        currentProgress.iconName
                    } else {
                        action.systemImage
                    }
                    NeiroMenuButton(LocalizedStringKey(favourite?.title ?? actionTitle),
                                    systemImage: actionImage, trailingImage: true) {
                        callback(work, action)
                    }
                    .disabled((favourite?.disabled ?? false) || (action == .copyRJ && !work.hasFormalCatalogIdentity))
                    Divider()
                }
            }
            if work.sourceMount != nil {
                if let onRefreshMetadata {
                    NeiroMenuButton("刷新作品", systemImage: "arrow.2.circlepath", trailingImage: true) {
                        onRefreshMetadata(work)
                    }
                    Divider()
                }
            } else if let onRefreshMainSiteWork {
                NeiroMenuButton("刷新作品", systemImage: "arrow.2.circlepath", trailingImage: true) {
                    onRefreshMainSiteWork()
                }
                Divider()
            }
            NeiroMenuButton("屏蔽作品", systemImage: "eye.slash", trailingImage: true) {
                do {
                    try BlockTarget.work(work).block(in: blocklist)
                    NeiroHaptics.notification(.success)
                } catch {
                    blockError = NetworkErrorText.message(for: error)
                }
            }
            if let onRemoveFromPlaylist {
                Divider()
                NeiroMenuButton("从列表移除", systemImage: "trash", role: .destructive, trailingImage: true) {
                    onRemoveFromPlaylist(work)
                }
            }
        }
    }

    private var isWorkInAnyPlaylist: Bool {
        if let mount = work.sourceMount {
            let entryKey = LocalPersonalPlaylistEntry(
                kind: .webWork(identityKey: mount.identityKey),
                addedAt: .distantPast
            ).stableKey
            return ExternalPersonalLibraryStore.shared.playlistMembershipCount(for: entryKey, scope: .external) > 0
        }
        guard !work.isLocalImported else { return false }
        return (playlistMembership?.nonSystemMembershipCount(workID: work.id) ?? 0) > 0
    }
}

/// Button 保留默认无障碍动作；短按识别成功后才打开详情。
private struct WorkCardActivationStyle: PrimitiveButtonStyle {
    let onLongPress: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .neiroContextActivation(onOpen: {
                if isEnabled { configuration.trigger() }
            }, minimumDuration: 0.35, onLongPress: {
                guard isEnabled else { return }
                NeiroHaptics.impact(.medium)
                onLongPress()
            })
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { if isEnabled { configuration.trigger() } }
    }
}

/// 封面编号与进度标记；窄卡片优先保留完整进度，编号在剩余空间截尾。
struct WorkCardTopBadges: View {
    let displayID: String
    let progress: ReviewProgress?
    var leadingArtworkBadge: AnyView? = nil

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            if let leadingArtworkBadge {
                leadingArtworkBadge
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text(displayID)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(NeiroTheme.mediaPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(NeiroTheme.mediaScrim, in: RoundedRectangle(cornerRadius: 7))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityLabel("作品编号：\(displayID)")
            }
            if let progress {
                HStack(spacing: 3) {
                    Image(systemName: progress.iconName)
                        .font(.system(size: 9, weight: .semibold))
                    Text(progress.localizedKey)
                        .font(.system(size: 10, weight: .semibold))
                }
                .foregroundStyle(.white)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(NeiroTheme.accentCrimson, in: RoundedRectangle(cornerRadius: 7))
                .layoutPriority(1)
                .accessibilityLabel(String(format: NeiroLocalization.string("已标记：%@"), progress.displayName))
            }
        }
        .padding(8)
    }
}

/// 作品卡片与长按预览共用的封面、创作者、标签和播放信息。
struct WorkCardContent: View {
    let work: Work
    let coverURL: URL?
    var density: CardDensity = .detail
    /// 预览使用固定封面尺寸，避免系统测量将其压缩为网格卡片大小。
    var coverFrame: CGSize? = nil
    /// 封面左下保留给排名等外部角标，与右上进度、右下日期分离。
    var artworkBottomLeading: AnyView? = nil
    var artworkTopLeading: AnyView? = nil
    var cornerSourceCode: String? = nil
    var showsFullTitle = false
    var initialCoverImage: RemoteImageSeed? = nil
    var coverReloadToken: Int = 0
    var onLoadedCoverImage: (@MainActor (URL, UIImage) -> Void)? = nil
    var isMenuPreview = false
    var suppressesRawExternalTags = false
    var hidesLegacyUpdatedDate = false
    var hidesSourceBadgeInCard = false
    var appliesBlocklistBadge = false
    /// 标记状态优先来自共享服务；独立预览未注入服务时使用作品快照。
    @Environment(UserReviewService.self) private var review: UserReviewService?
    @Environment(BlocklistStore.self) private var blocklist: BlocklistStore?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.workMenuArtworkTransition) private var artworkTransition
    @Environment(\.isDetachedCrossSiteOrigin) private var isDetachedOrigin

    private var usesRichCatalogProvider: Bool {
        guard let providerID = work.sourceMount?.providerID else { return false }
        return ExternalSourceID.usesRichCatalogPresentation(providerID: providerID)
    }

    private var isRichExternalWork: Bool {
        guard let metadata = work.externalMetadata, usesRichCatalogProvider else {
            return false
        }
        return metadata.hasRichCatalogFields || metadata.updatedDate == nil || hidesLegacyUpdatedDate
    }

    var body: some View {
        VStack(alignment: .leading, spacing: NeiroLayout.informationSpacing) {
            artwork

            Text(work.title)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(NeiroTheme.textPrimary)
                .lineLimit(showsFullTitle ? nil : (work.sourceMount == nil || isRichExternalWork ? 2 : 1))
                .truncationMode(.tail)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)

            if work.sourceMount != nil && usesRichCatalogProvider && suppressesRawExternalTags {
                ExternalWorkRichSkeletonRows()
            } else if work.isLocalImported && suppressesRawExternalTags {
                ExternalWorkRichSkeletonRows()
            } else if work.sourceMount != nil && !isRichExternalWork {
                if let metadata = work.externalMetadata, metadata.hasContent {
                    ExternalWorkCardMetadata(
                        metadata: metadata,
                        presentation: isMenuPreview ? .full : .compact,
                        suppressesRawTags: suppressesRawExternalTags
                    )
                } else if suppressesRawExternalTags {
                    ExternalWorkTagSkeletonRow()
                }
            } else {
                metaLineView
                if suppressesRawExternalTags {
                    ExternalWorkTagSkeletonRow()
                } else {
                    tagFlow
                }
                footer
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }


    private var coverBase: some View {
        Color(.secondarySystemBackground)
            .overlay {
                RemoteImage(url: coverURL, contentMode: .fill,
                            targetPointSize: coverFrame ?? CGSize(width: 360, height: 270),
                            initialImage: initialCoverImage,
                            reloadToken: coverReloadToken,
                            fallbackImage: (suppressesRawExternalTags && coverURL == nil)
                                ? nil
                                : ExternalFallbackArtwork.cardFallbackImage(for: work, isSourceRemoved: isExternalSourceRemoved),
                            onLoadedImage: onLoadedCoverImage)
            }
    }

    private var artwork: some View {
        Group {
            if let coverFrame {
                coverBase.frame(width: coverFrame.width, height: coverFrame.height)
            } else {
                coverBase
                    .aspectRatio(4.0 / 3.0, contentMode: .fit)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .background {
            if let artworkTransition {
                WorkMenuArtworkAnchor(transition: artworkTransition, isPreview: isMenuPreview)
            }
        }
        .overlay(alignment: .top) {
            WorkCardTopBadges(
                displayID: work.cardDisplayId(hidesSourceBadge: hidesSourceBadgeInCard),
                progress: markedProgress,
                leadingArtworkBadge: artworkTopLeading
            )
        }
        .overlay(alignment: .bottomTrailing) {
            if let date = releaseShort {
                Text(date)
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(NeiroTheme.mediaPrimary)
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(NeiroTheme.mediaScrim, in: RoundedRectangle(cornerRadius: 7))
                    .padding(8)
            }
        }
        .overlay(alignment: .bottomLeading) {
            let resolvedCornerSourceCode = cornerSourceCode?.trimmingCharacters(in: .whitespacesAndNewlines)
            let hasCornerSourceCode = !(resolvedCornerSourceCode ?? "").isEmpty
            let isRevealedBlocked = appliesBlocklistBadge
                && (blocklist?.temporarilyRevealsBlocked ?? false)
                && (blocklist?.isBlocked(work) ?? false)
            if artworkBottomLeading != nil || hasCornerSourceCode || isRevealedBlocked {
                HStack(spacing: 4) {
                    if let artworkBottomLeading {
                        artworkBottomLeading
                    }
                    if let code = resolvedCornerSourceCode, !code.isEmpty {
                        Text(verbatim: code)
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(NeiroTheme.mediaPrimary)
                            .lineLimit(1)
                            .fixedSize()
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2.5)
                            .background(NeiroTheme.mediaScrim, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                            .padding(.leading, artworkBottomLeading == nil ? 8 : -2)
                            .padding(.vertical, 8)
                    }
                    if isRevealedBlocked {
                        Text("已屏蔽")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(NeiroTheme.mediaPrimary)
                            .lineLimit(1)
                            .fixedSize()
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2.5)
                            .background(NeiroTheme.mediaScrim, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                            .padding(.leading, hasCornerSourceCode ? 0 : (artworkBottomLeading == nil ? 8 : -2))
                            .padding(.vertical, 8)
                    }
                }
                .allowsHitTesting(false)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        // 浅色模式使用轻细描边分隔底色，避免多卡片瀑布流在弹窗缩放期间产生离屏阴影重绘与额外原生视图。
        .overlay {
            if colorScheme == .light {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(NeiroTheme.hairline.opacity(0.65), lineWidth: 0.5)
            }
        }
    }


    /// 完整显示社团与声优，超出单行时允许横向滚动。
    @ViewBuilder
    private var metaLineView: some View {
        let modelVAs = (work.vas ?? []).map(\.name)
        let effectiveVAs = modelVAs.isEmpty ? (isRichExternalWork ? (work.externalMetadata?.voiceActors ?? []) : []) : modelVAs
        let circleText = work.circleTitle.isEmpty ? (isRichExternalWork ? (work.externalMetadata?.circleName ?? "") : "") : work.circleTitle
        if !circleText.isEmpty || !effectiveVAs.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    if !circleText.isEmpty {
                        Text(circleText)
                            .foregroundStyle(NeiroTheme.infoText)
                        if !effectiveVAs.isEmpty {
                            Text(" ｜ ")
                                .foregroundStyle(NeiroTheme.textTertiary)
                        }
                    }
                    if !effectiveVAs.isEmpty {
                        Text(effectiveVAs.joined(separator: " ∙ "))
                            .foregroundStyle(NeiroTheme.accentText)
                    }
                }
                .font(.caption2)
                .lineLimit(1)
            }
        }
    }


    @ViewBuilder private var footerItems: some View {
        let effectiveRate = work.rateAverage2dp ?? (isRichExternalWork ? work.externalMetadata?.rating : nil)
        if let rate = effectiveRate, rate > 0 {
            HStack(spacing: 2) {
                Image(systemName: "star.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(NeiroTheme.starColor)
                Text(String(format: "%.1f", rate))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(NeiroTheme.textSecondary)
            }
        }

        let effectiveDuration = work.duration ?? (isRichExternalWork ? work.externalMetadata?.totalDurationSeconds : nil)
        if let dur = effectiveDuration, dur > 0 {
            HStack(spacing: 2) {
                Image(systemName: "clock")
                    .font(.system(size: 9))
                Text(formatDurationCompact(dur))
                    .font(.caption2.monospacedDigit())
            }
            .foregroundStyle(NeiroTheme.textSecondary)
        }

        let effectiveReviewCount = work.reviewCount ?? (isRichExternalWork ? work.externalMetadata?.reviewCount : nil)
        if let rc = effectiveReviewCount, rc > 0 {
            HStack(spacing: 2) {
                Image(systemName: "text.bubble")
                    .font(.system(size: 9))
                Text("\(rc)")
                    .font(.caption2.monospacedDigit())
            }
            .foregroundStyle(NeiroTheme.textSecondary)
        }

        if let ageText = cardAgeLabel, let ageColor = cardAgeColor {
            Text(ageText.neiroLocalized)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(ageColor)
        }

        if work.hasSubtitle == true {
            Image(systemName: "captions.bubble.fill")
                .font(.system(size: 10))
                .foregroundStyle(NeiroTheme.accentText)
        }
    }

    /// 底部信息优先单行，窄屏时自动换行以保留全部信息。
    private var footer: some View {
        FlowLayout(spacing: 8) {
            footerItems
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(minHeight: 14, alignment: .leading)
    }

    private var effectiveAgeString: String? {
        work.age ?? (isRichExternalWork ? work.externalMetadata?.ageRating : nil)
    }

    private var cardAgeLabel: String? {
        guard let age = effectiveAgeString, !age.isEmpty else { return nil }
        let lower = age.lowercased()
        if lower.contains("adult") || lower.contains("r18") || lower.contains("extreme") || age.contains("18") || age.contains("成年") { return "R18" }
        if lower.contains("r15") || lower.contains("r-15") || age.contains("15") { return "R15" }
        if lower.contains("general") || lower.contains("all") || age.contains("全") { return "全年龄" }
        return nil
    }

    private var cardAgeColor: Color? {
        guard let age = effectiveAgeString, !age.isEmpty else { return nil }
        let lower = age.lowercased()
        if lower.contains("adult") || lower.contains("r18") || lower.contains("extreme") || age.contains("18") || age.contains("成年") {
            return NeiroTheme.dangerText
        }
        if lower.contains("r15") || lower.contains("r-15") || age.contains("15") { return NeiroTheme.warningText }
        if lower.contains("general") || lower.contains("all") || age.contains("全") {
            return NeiroTheme.successText
        }
        return nil
    }


    private var visibleTags: [Tag] { work.visibleTags }

    private var displayTags: [Tag] {
        visibleTags.prefix(density.maxTags).map { $0 }
    }

    private var extraTagCount: Int {
        if isRichExternalWork {
            let count = work.externalMetadata?.genres.count ?? 0
            return max(0, count - density.maxTags)
        }
        return max(0, visibleTags.count - density.maxTags)
    }

    private var tagFlow: some View {
        FlowLayout(spacing: 6) {
            if isRichExternalWork {
                let genres = work.externalMetadata?.genres ?? []
                ForEach(Array(genres.prefix(density.maxTags).enumerated()), id: \.offset) { _, name in
                    tagTextBadge(name, isWeak: false)
                }
            } else {
                ForEach(displayTags, id: \.id) { tag in
                    tagBadge(tag)
                }
            }
            if extraTagCount > 0 {
                Text("+\(extraTagCount)")
                    .lineLimit(1)
                    .foregroundStyle(NeiroTheme.textSecondary)
                    .font(.system(size: 9))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(NeiroTheme.controlFill, in: RoundedRectangle(cornerRadius: 6))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func tagBadge(_ tag: Tag) -> some View {
        tagTextBadge(tag.name, isWeak: tag.visibility == .weak)
    }

    @ViewBuilder
    private func tagTextBadge(_ name: String, isWeak: Bool) -> some View {
        Text(name)
            .lineLimit(1)
            .foregroundStyle(isWeak ? NeiroTheme.textTertiary : NeiroTheme.textSecondary)
            .truncationMode(.tail)
            .frame(maxWidth: 90)
            .font(.system(size: 9))
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(NeiroTheme.controlFill, in: RoundedRectangle(cornerRadius: 6))
            .weakDottedUnderline(
                isActive: isWeak,
                color: NeiroTheme.textTertiary,
                horizontalPadding: 3
            )
    }

    /// 将日期转换为带年份的紧凑格式，容忍带时间的 ISO 日期。
    /// 无法解析时保留日期部分，避免时间内容挤占角标。
    private var releaseShort: String? {
        let raw = work.release ?? (isRichExternalWork ? (work.externalMetadata?.releaseDate ?? work.externalMetadata?.publishedDate) : nil)
        guard let r = raw, !r.isEmpty else { return nil }
        let datePart = r.prefix { $0 != "T" && $0 != "t" && $0 != " " }
            .replacingOccurrences(of: "/", with: "-")
        let parts = datePart.split(separator: "-")
        guard parts.count >= 3 else {
            let trimmed = datePart.trimmingCharacters(in: .whitespaces)
            return trimmed.isEmpty ? nil : trimmed
        }
        let year = parts[0].count == 4 ? parts[0].suffix(2) : parts[0]
        return "\(year)-\(parts[1])-\(parts[2])"
    }

    /// 优先读取已加载的权威标记快照，包括已确认无状态。
    /// 服务未注入或该作品尚未加载时使用作品自带进度，避免把服务存在误判为缓存就绪。
    private var isExternalSourceRemoved: Bool {
        guard let mount = work.sourceMount else { return false }
        return ExternalPersonalLibraryStore.shared.webWorkRecord(for: mount.identityKey)?.isSourceRemoved == true
    }

    private var markedProgress: ReviewProgress? {
        if work.sourceMount == nil && isDetachedOrigin {
            return nil
        }
        return work.resolvedMarkedProgress(review: review)
    }

    private func formatDurationCompact(_ seconds: Int) -> String {
        let h = seconds / 3600
        let m = (seconds % 3600) / 60
        if h > 0 {
            let mh = Double(seconds) / 3600.0
            return String(format: "%.1fh", mh)
        }
        return "\(m)m"
    }
}

/// 列表只给出单行摘要；详情和长按预览共享同一份来源标签。
struct ExternalWorkTags: View {
    enum Presentation { case compact, full }

    let genres: [String]
    var presentation: Presentation = .compact
    private static let compactTagLimit = 2

    var body: some View {
        Group {
            if presentation == .compact {
                HStack(spacing: 4) {
                    ForEach(Array(genres.prefix(Self.compactTagLimit).enumerated()), id: \.offset) { _, name in
                        chip(name)
                    }
                    if genres.count > Self.compactTagLimit {
                        chip("+\(genres.count - Self.compactTagLimit)")
                            .fixedSize(horizontal: true, vertical: false)
                            .layoutPriority(1)
                            .accessibilityLabel("其余 \(genres.count - Self.compactTagLimit) 个标签")
                    }
                }
            } else {
                FlowLayout(spacing: 4) {
                    ForEach(Array(genres.enumerated()), id: \.offset) { _, name in
                        chip(name)
                    }
                }
            }
        }
        .font((presentation == .compact ? Font.system(size: 9) : .caption2).weight(.medium))
        .foregroundStyle(NeiroTheme.textSecondary)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func chip(_ name: String) -> some View {
        Text(name)
            .lineLimit(presentation == .compact ? 1 : nil)
            .truncationMode(.tail)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(NeiroTheme.controlFill, in: RoundedRectangle(cornerRadius: 6))
    }
}

/// 列表补全尚未落盘前隐藏原生站点标签，避免标签闪烁与卡片高度跳变。
struct ExternalWorkTagSkeletonRow: View {
    var body: some View {
        HStack(spacing: 4) {
            NeiroSkeletonBlock(cornerRadius: 6)
                .frame(width: 44, height: 18)
            NeiroSkeletonBlock(cornerRadius: 6)
                .frame(width: 56, height: 18)
            NeiroSkeletonBlock(cornerRadius: 6)
                .frame(width: 40, height: 18)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityHidden(true)
    }
}

/// 外源富卡片待懒加载期间与主站卡片等高的三层扫光骨架（社团声优行 + 标签行 + 底部指标行）。
struct ExternalWorkRichSkeletonRows: View {
    var body: some View {
        VStack(alignment: .leading, spacing: NeiroLayout.informationSpacing) {
            NeiroSkeletonBlock(cornerRadius: 4)
                .padding(.trailing, 38)
                .frame(height: 11)

            ExternalWorkTagSkeletonRow()

            NeiroSkeletonBlock(cornerRadius: 4)
                .padding(.trailing, 62)
                .frame(height: 11)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityHidden(true)
    }
}

/// 标签保留外源语义，不参与站内标签导航或屏蔽。
struct ExternalWorkCardMetadata: View {
    let metadata: ExternalWorkMetadata
    var presentation: ExternalWorkTags.Presentation = .compact
    var suppressesRawTags = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if suppressesRawTags {
                ExternalWorkTagSkeletonRow()
            } else if !metadata.genres.isEmpty {
                ExternalWorkTags(genres: metadata.genres, presentation: presentation)
            }

            if metadata.rating != nil || metadata.price != nil || metadata.salesCount != nil {
                FlowLayout(spacing: 8) {
                    if let rating = metadata.rating, rating > 0 {
                        HStack(spacing: 3) {
                            Image(systemName: "star.fill")
                                .foregroundStyle(NeiroTheme.starColor)
                            Text(String(format: "%.1f", rating))
                            if let count = metadata.ratingCount, count > 0 {
                                Text("(\(count))")
                            }
                        }
                    }
                    if let price = metadata.price, price >= 0 {
                        Group {
                            if price == 0 { Text("免费") } else { Text("\(price) JPY") }
                        }
                        .foregroundStyle(NeiroTheme.accentText)
                        .fixedSize(horizontal: true, vertical: false)
                    }
                    if let sales = metadata.salesCount, sales > 0 {
                        Text("售出 \(sales)")
                    }
                }
                .font(.caption2)
                .foregroundStyle(NeiroTheme.textSecondary)
            }

            if let date = metadata.updatedDate, !date.isEmpty {
                Text(String(format: NeiroLocalization.string("更新 · %@"), date))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(NeiroTheme.textSecondary)
            } else if let date = metadata.releaseDate, !date.isEmpty {
                Text("发售 · \(String(date.prefix(10)))")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(NeiroTheme.textSecondary)
            } else if let date = metadata.publishedDate, !date.isEmpty {
                Text("发布 · \(String(date.prefix(10)))")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(NeiroTheme.textSecondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 展示封面、创作者、标签与播放信息的作品卡片。
/// 详细模式保留全部标签，紧凑模式显示摘要。
struct WorkCard: View {
    let work: Work
    let coverURL: URL?
    var density: CardDensity = .detail
    var layoutMode: WorkCardLayoutMode? = nil
    var onTap: (() -> Void)? = nil
    /// 由宿主路由业务动作及后续呈现，卡片不自行管理登录或表单。
    var onContextAction: ((Work, WorkContextAction) -> Void)? = nil
    /// 收藏状态由持有库服务的宿主提供；缺省时使用静态动作描述。
    var favouriteLabel: ((Work) -> (title: String, image: String, disabled: Bool))? = nil
    var onRefreshMetadata: ((Work) -> Void)? = nil
    var onRematchLocalWork: ((Work) -> Void)? = nil
    var onRemoveLocalWork: ((Work) -> Void)? = nil
    var onRemoveFromPlaylist: ((Work) -> Void)? = nil
    var artworkBottomLeading: AnyView? = nil
    var artworkTopLeading: AnyView? = nil
    var cornerSourceCode: String? = nil
    var coverReloadToken: Int = 0
    var suppressesRawExternalTags = false
    var hidesLegacyUpdatedDate = false
    var hidesSourceBadgeInCard = false
    var appliesBlocklistBadge = false
    @Environment(\.asmrAPI) private var api
    @Environment(\.sourceRequestContext) private var sourceRequestContext
    @Environment(\.isDetachedCrossSiteOrigin) private var isDetachedOrigin
    @Environment(UserLibraryService.self) private var library: UserLibraryService?
    @Environment(UserReviewService.self) private var review: UserReviewService?
    @Environment(AuthSession.self) private var auth: AuthSession?
    @AppStorage(InteractionPreferencesKeys.workCardLayoutMode) private var storedLayoutModeRaw = WorkCardLayoutMode.grid.rawValue
    @State private var coverImage: RemoteImageSeed?
    @State private var artworkTransition = WorkMenuArtworkTransition()
    @State private var refreshedWork: Work?
    @State private var imageReloadToken: Int = 0
    @State private var isRefreshingMainSite = false
    @State private var refreshGeneration: UInt64 = 0
    @State private var refreshTask: Task<Void, Never>?

    private var displayedWork: Work {
        refreshedWork?.id == work.id ? refreshedWork! : work
    }

    private var effectiveLayoutMode: WorkCardLayoutMode {
        layoutMode ?? (WorkCardLayoutMode(rawValue: storedLayoutModeRaw) ?? .grid)
    }

    private var isRefreshingLocalWork: Bool {
        work.isLocalImported && LocalAudioLibraryStore.shared.refreshingWorkIDs.contains(work.id)
    }

    private var effectiveCoverReloadToken: Int {
        coverReloadToken &+ imageReloadToken
    }

    var body: some View {
        Button(action: { onTap?() }) {
            Group {
                if effectiveLayoutMode == .list {
                    ExperimentalListWorkCardContent(
                        work: displayedWork,
                        coverURL: coverURL,
                        density: density,
                        artworkBottomLeading: artworkBottomLeading,
                        artworkTopLeading: artworkTopLeading,
                        cornerSourceCode: cornerSourceCode,
                        initialCoverImage: coverImage,
                        coverReloadToken: effectiveCoverReloadToken,
                        onLoadedCoverImage: { url, image in
                            coverImage = RemoteImageSeed(url: url, image: image)
                        },
                        suppressesRawExternalTags: suppressesRawExternalTags || isRefreshingMainSite || isRefreshingLocalWork,
                        hidesLegacyUpdatedDate: hidesLegacyUpdatedDate,
                        hidesSourceBadgeInCard: hidesSourceBadgeInCard,
                        appliesBlocklistBadge: appliesBlocklistBadge
                    )
                } else {
                    WorkCardContent(work: displayedWork, coverURL: coverURL, density: density,
                                    artworkBottomLeading: artworkBottomLeading, artworkTopLeading: artworkTopLeading,
                                    cornerSourceCode: cornerSourceCode,
                                    initialCoverImage: coverImage,
                                    coverReloadToken: effectiveCoverReloadToken,
                                    onLoadedCoverImage: { url, image in
                                        coverImage = RemoteImageSeed(url: url, image: image)
                                    },
                                    suppressesRawExternalTags: suppressesRawExternalTags || isRefreshingMainSite || isRefreshingLocalWork,
                                    hidesLegacyUpdatedDate: hidesLegacyUpdatedDate,
                                    hidesSourceBadgeInCard: hidesSourceBadgeInCard,
                                    appliesBlocklistBadge: appliesBlocklistBadge)
                }
            }
            .contentShape(Rectangle())
        }
        .frame(maxWidth: .infinity)
        .accessibilityIdentifier("work-card-\(work.id)")
        .environment(\.sourceRequestContext, displayedWork.sourceMount == nil ? sourceRequestContext : .external)
        .modifier(WorkCardContextMenuModifier(
            work: displayedWork,
            coverURL: coverURL,
            callback: onContextAction,
            favouriteLabel: favouriteLabel,
            onRefreshMetadata: onRefreshMetadata,
            onRefreshMainSiteWork: (!isDetachedOrigin && work.sourceMount == nil && !work.isLocalImported) ? { refreshMainSiteWork() } : nil,
            onRematchLocalWork: onRematchLocalWork,
            onRemoveLocalWork: onRemoveLocalWork,
            onRemoveFromPlaylist: onRemoveFromPlaylist,
            artworkBottomLeading: artworkBottomLeading,
            artworkTopLeading: artworkTopLeading,
            cornerSourceCode: cornerSourceCode,
            coverImage: coverImage,
            coverReloadToken: effectiveCoverReloadToken,
            hidesSourceBadgeInCard: hidesSourceBadgeInCard,
            appliesBlocklistBadge: appliesBlocklistBadge
        ))
        .environment(\.workMenuArtworkTransition, artworkTransition)
        .onChange(of: coverReloadToken) { _, _ in
            refreshedWork = nil
            coverImage = nil
        }
        .onChange(of: work) { _, _ in
            if refreshedWork?.id == work.id {
                refreshedWork = nil
            }
        }
        .onChange(of: work.id) { _, _ in
            refreshTask?.cancel()
            refreshTask = nil
            refreshGeneration &+= 1
            refreshedWork = nil
            imageReloadToken = 0
            isRefreshingMainSite = false
            coverImage = nil
        }
        .onDisappear {
            refreshTask?.cancel()
            refreshTask = nil
            refreshGeneration &+= 1
        }
    }

    /// 长按主站卡片「刷新作品」：仅清理并重拉当前作品封面与主站最新详情信息，不触发 DLsite 请求。
    private func refreshMainSiteWork() {
        guard work.sourceMount == nil, !isRefreshingMainSite else { return }
        let targetID = work.id
        refreshTask?.cancel()
        refreshGeneration &+= 1
        let gen = refreshGeneration
        coverImage = nil
        guard let api else {
            imageReloadToken &+= 1
            return
        }
        isRefreshingMainSite = true
        let originRoute: APIOriginRoute = SelfHostedServerStore.shared.currentRouteOverride.map { .selfHosted($0) } ?? .official
        refreshTask = Task { @MainActor in
            defer {
                if refreshGeneration == gen {
                    isRefreshingMainSite = false
                }
            }
            let imageContext = originRoute.sourceRequestContext
            var targetURLs = [
                api.coverURL(workId: targetID, type: "main", originRoute: originRoute),
                api.coverURL(workId: targetID, type: "240x240", originRoute: originRoute)
            ]
            if let coverURL { targetURLs.append(coverURL) }
            await ImageLoader.invalidateCachedImages(for: targetURLs, sourceContext: imageContext)
            guard !Task.isCancelled, refreshGeneration == gen else { return }
            imageReloadToken &+= 1
            do {
                let fresh = try await api.getWork(id: targetID, originRoute: originRoute, ignoresLocalCache: true)
                guard !Task.isCancelled, refreshGeneration == gen else { return }
                refreshedWork = fresh
                WorkMetadataSnapshotStore.shared.record(mainSiteWork: fresh)
                review?.hydrate(from: fresh)
            } catch {
                guard !Task.isCancelled, refreshGeneration == gen else { return }
                if error.isWorkNotFoundAPIError {
                    await AudioPlayerService.shared.purgeDeletedServerWork(
                        workID: targetID,
                        api: api,
                        originRoute: originRoute
                    )
                    return
                }
            }
            if auth?.state == .authenticated,
               !Task.isCancelled, refreshGeneration == gen {
                await library?.loadFavouriteStatus(workID: targetID)
                await review?.ensureCompleteReview(for: targetID, forceRefresh: true)
            }
        }
    }
}
