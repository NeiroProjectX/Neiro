import SwiftUI
import UIKit


/// 为弱相关标签绘制点状下划线，与普通标签区分。
struct WeakTagUnderlineModifier: ViewModifier {
    let isActive: Bool
    let color: Color
    let horizontalPadding: CGFloat

    func body(content: Content) -> some View {
        if isActive {
            content.overlay(alignment: .bottom) {
                Canvas { context, size in
                    var path = Path()
                    let y = size.height - 0.5
                    path.move(to: CGPoint(x: 0, y: y))
                    path.addLine(to: CGPoint(x: size.width, y: y))
                    context.stroke(
                        path,
                        with: .color(color.opacity(0.6)),
                        style: StrokeStyle(lineWidth: 1, dash: [1.5, 2])
                    )
                }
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
    var artworkBottomLeading: AnyView? = nil
    var artworkTopLeading: AnyView? = nil
    var coverImage: RemoteImageSeed? = nil
    @Environment(BlocklistStore.self) private var blocklist
    @State private var blockError: String?
    @State private var isPresented = false

    func body(content: Content) -> some View {
        content
            .buttonStyle(WorkCardActivationStyle(onLongPress: { isPresented = true }))
            .neiroCompactPopover(isPresented: $isPresented, preview: AnyView(menuPreview),
                                 presentationStyle: .work, appearance: .compactActions) {
                menuButtons
            }
            .accessibilityAction(named: Text("更多操作")) { isPresented = true }
            .alert("屏蔽失败", isPresented: Binding(
                get: { blockError != nil },
                set: { if !$0 { blockError = nil } }
            )) {
                Button("好", role: .cancel) { blockError = nil }
            } message: {
                Text(blockError ?? "")
            }
    }

    private var menuPreview: some View {
        WorkCardContent(work: work, coverURL: coverURL, density: .detail,
                        artworkBottomLeading: artworkBottomLeading, artworkTopLeading: artworkTopLeading,
                        showsFullTitle: true, initialCoverImage: coverImage, isMenuPreview: true)
            .padding(10)
            .frame(maxWidth: 320, alignment: .leading)
    }

    @ViewBuilder
    private var menuButtons: some View {
        if let callback {
            ForEach(WorkContextAction.allCases, id: \.self) { action in
                let favourite = action == .favourite ? favouriteLabel?(work) : nil
                NeiroMenuButton(LocalizedStringKey(favourite?.title ?? action.title),
                                systemImage: favourite?.image ?? action.systemImage, trailingImage: true) {
                    callback(work, action)
                }
                .disabled((favourite?.disabled ?? false) || (action == .copyRJ && !hasRealRJ))
                Divider()
            }
        }
        NeiroMenuButton("屏蔽作品", systemImage: "eye.slash", trailingImage: true) {
            do {
                try BlockTarget.work(work).block(in: blocklist)
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            } catch {
                blockError = NetworkErrorText.message(for: error)
            }
        }
    }

    private var hasRealRJ: Bool {
        guard let sid = work.sourceId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !sid.isEmpty else { return false }
        return sid.range(of: #"^RJ\d{6,8}$"#, options: [.regularExpression, .caseInsensitive]) != nil
    }
}

/// Button 保留默认无障碍动作；短按识别成功后才打开详情。
private struct WorkCardActivationStyle: PrimitiveButtonStyle {
    let onLongPress: () -> Void
    @Environment(\.isEnabled) private var isEnabled
    @State private var feedback = UIImpactFeedbackGenerator(style: .medium)

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .neiroContextActivation(onOpen: {
                if isEnabled { configuration.trigger() }
            }, minimumDuration: 0.35, onLongPress: {
                guard isEnabled else { return }
                feedback.impactOccurred(intensity: 0.75)
                onLongPress()
            })
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { if isEnabled { configuration.trigger() } }
            // 出现时预热触感反馈，避免在手势识别期间更新状态。
            .onAppear { if isEnabled { feedback.prepare() } }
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
    var showsFullTitle = false
    var initialCoverImage: RemoteImageSeed? = nil
    var onLoadedCoverImage: (@MainActor (URL, UIImage) -> Void)? = nil
    var isMenuPreview = false
    /// 标记状态优先来自共享服务；独立预览未注入服务时使用作品快照。
    @Environment(UserReviewService.self) private var review: UserReviewService?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.workMenuArtworkTransition) private var artworkTransition

    var body: some View {
        VStack(alignment: .leading, spacing: NeiroLayout.informationSpacing) {
            artwork

            Text(work.title)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(NeiroTheme.textPrimary)
                .lineLimit(showsFullTitle ? nil : (work.sourceMount == nil ? 2 : 1))
                .truncationMode(.tail)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)

            if work.sourceMount != nil {
                if let metadata = work.externalMetadata, metadata.hasContent {
                    ExternalWorkCardMetadata(metadata: metadata, presentation: isMenuPreview ? .full : .compact)
                }
            } else {
                metaLineView
                tagFlow
                footer
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // 仅裁切封面圆角，避免截断标题、标签与底部信息。
    }


    private var coverBase: some View {
        Color(.secondarySystemBackground)
            .overlay {
                RemoteImage(url: coverURL, contentMode: .fill, initialImage: initialCoverImage,
                            onLoadedImage: onLoadedCoverImage)
            }
    }

    private var artwork: some View {
        Group {
            if let coverFrame {
                coverBase.frame(width: coverFrame.width, height: coverFrame.height)
            } else {
                coverBase.aspectRatio(4.0 / 3.0, contentMode: .fit)
            }
        }
        .background {
            if let artworkTransition {
                WorkMenuArtworkAnchor(transition: artworkTransition, isPreview: isMenuPreview)
            }
        }
        .overlay(alignment: .top) {
            WorkCardTopBadges(
                displayID: work.displayId,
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
            if let artworkBottomLeading {
                artworkBottomLeading.allowsHitTesting(false)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.16 : 0.04), radius: 6, y: 2)
    }


    /// 完整显示社团与声优，超出单行时允许横向滚动。
    @ViewBuilder
    private var metaLineView: some View {
        let vas = work.vas ?? []
        let circleText = work.circleTitle
        if !circleText.isEmpty || !vas.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    if !circleText.isEmpty {
                        Text(circleText)
                            .foregroundStyle(NeiroTheme.infoText)
                        if !vas.isEmpty {
                            Text(" ｜ ")
                                .foregroundStyle(NeiroTheme.textTertiary)
                        }
                    }
                    ForEach(Array(vas.enumerated()), id: \.element.id) { idx, va in
                        if idx > 0 {
                            Text(" ∙ ")
                                .foregroundStyle(NeiroTheme.textTertiary)
                        }
                        Text(va.name)
                            .foregroundStyle(NeiroTheme.accentText)
                    }
                }
                .font(.caption2)
                .lineLimit(1)
            }
        }
    }


    @ViewBuilder private var footerItems: some View {
        if let rate = work.rateAverage2dp, rate > 0 {
            HStack(spacing: 2) {
                Image(systemName: "star.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(NeiroTheme.starColor)
                Text(String(format: "%.1f", rate))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(NeiroTheme.textSecondary)
            }
        }

        if let dur = work.duration, dur > 0 {
            HStack(spacing: 2) {
                Image(systemName: "clock")
                    .font(.system(size: 9))
                Text(formatDurationCompact(dur))
                    .font(.caption2.monospacedDigit())
            }
            .foregroundStyle(NeiroTheme.textSecondary)
        }

        if let rc = work.reviewCount, rc > 0 {
            HStack(spacing: 2) {
                Image(systemName: "text.bubble")
                    .font(.system(size: 9))
                Text("\(rc)")
                    .font(.caption2.monospacedDigit())
            }
            .foregroundStyle(NeiroTheme.textSecondary)
        }

        if let ageText = cardAgeLabel, let ageColor = cardAgeColor {
            Text(ageText)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(ageColor)
        }

        if work.hasSubtitle == true {
            Image(systemName: "captions.bubble.fill")
                .font(.system(size: 10))
                .foregroundStyle(NeiroTheme.accentText)
        }
    }

    /// 底部信息优先单行，窄屏时换行以保留全部信息。
    private var footer: some View {
        ViewThatFits(in: .horizontal) {
            // 按理想宽度测量，超出时交由流式布局换行。
            HStack(spacing: 8) {
                footerItems
                Spacer(minLength: 0)
            }
            .fixedSize(horizontal: true, vertical: false)
            .frame(minHeight: 14, alignment: .leading)

            FlowLayout(spacing: 8) {
                footerItems
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(minHeight: 14, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var cardAgeLabel: String? {
        guard let age = work.age, !age.isEmpty else { return nil }
        let lower = age.lowercased()
        if lower.contains("adult") || lower.contains("r18") { return "R18" }
        if lower.contains("r15") { return "R15" }
        if lower.contains("general") || lower.contains("all") { return "全年龄" }
        return nil
    }

    private var cardAgeColor: Color? {
        guard let age = work.age, !age.isEmpty else { return nil }
        let lower = age.lowercased()
        if lower.contains("adult") || lower.contains("r18") { return NeiroTheme.dangerText }
        if lower.contains("r15") { return NeiroTheme.warningText }
        if lower.contains("general") || lower.contains("all") { return NeiroTheme.successText }
        return nil
    }


    private var visibleTags: [Tag] { work.visibleTags }

    private var displayTags: [Tag] {
        visibleTags.prefix(density.maxTags).map { $0 }
    }

    private var extraTagCount: Int {
        max(0, visibleTags.count - density.maxTags)
    }

    private var tagFlow: some View {
        FlowLayout(spacing: 6) {
            ForEach(displayTags, id: \.id) { tag in
                tagBadge(tag)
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
        Text(tag.name)
            .lineLimit(1)
            .foregroundStyle(tag.visibility == .weak ? NeiroTheme.textTertiary : NeiroTheme.textSecondary)
            .truncationMode(.tail)
            .frame(maxWidth: 90)
            .font(.system(size: 9))
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(NeiroTheme.controlFill, in: RoundedRectangle(cornerRadius: 6))
            .weakDottedUnderline(
                isActive: tag.visibility == .weak,
                color: NeiroTheme.textTertiary,
                horizontalPadding: 3
            )
    }

    /// 将日期转换为带年份的紧凑格式，容忍带时间的 ISO 日期。
    /// 无法解析时保留日期部分，避免时间内容挤占胶囊。
    private var releaseShort: String? {
        guard let r = work.release, !r.isEmpty else { return nil }
        let datePart = r.prefix { $0 != "T" && $0 != "t" }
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
    private var markedProgress: ReviewProgress? {
        if let snapshot = review?.snapshot(for: work.id) {
            return snapshot.progress
        }
        return work.progress.flatMap { ReviewProgress(rawValue: $0) }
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

/// 标签保留外源语义，不参与站内标签导航或屏蔽。
struct ExternalWorkCardMetadata: View {
    let metadata: ExternalWorkMetadata
    var presentation: ExternalWorkTags.Presentation = .compact

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !metadata.genres.isEmpty {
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
                        Text(price == 0 ? "免费" : "\(price) JPY")
                            .foregroundStyle(NeiroTheme.accentText)
                        if metadata.strikethroughPrice != nil,
                           let discount = metadata.discountRate, discount > 0 {
                            Text("-\(discount)%")
                                .foregroundStyle(NeiroTheme.accentText)
                        }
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
    var onTap: (() -> Void)? = nil
    /// 由宿主路由业务动作及后续呈现，卡片不自行管理登录或表单。
    var onContextAction: ((Work, WorkContextAction) -> Void)? = nil
    /// 收藏状态由持有库服务的宿主提供；缺省时使用静态动作描述。
    var favouriteLabel: ((Work) -> (title: String, image: String, disabled: Bool))? = nil
    var artworkBottomLeading: AnyView? = nil
    var artworkTopLeading: AnyView? = nil
    @State private var coverImage: RemoteImageSeed?
    @State private var artworkTransition = WorkMenuArtworkTransition()

    var body: some View {
        Button(action: { onTap?() }) {
            WorkCardContent(work: work, coverURL: coverURL, density: density,
                            artworkBottomLeading: artworkBottomLeading, artworkTopLeading: artworkTopLeading,
                            initialCoverImage: coverImage,
                            onLoadedCoverImage: { url, image in
                                coverImage = RemoteImageSeed(url: url, image: image)
                            })
                .contentShape(Rectangle())
        }
        .frame(maxWidth: .infinity)
        .accessibilityIdentifier("work-card-\(work.id)")
        .modifier(WorkCardContextMenuModifier(
            work: work,
            coverURL: coverURL,
            callback: onContextAction,
            favouriteLabel: favouriteLabel,
            artworkBottomLeading: artworkBottomLeading,
            artworkTopLeading: artworkTopLeading,
            coverImage: coverImage
        ))
        .environment(\.workMenuArtworkTransition, artworkTransition)
    }
}
