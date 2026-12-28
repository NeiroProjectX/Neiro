import SwiftUI
import UIKit

/// 列表封面标准态与渐隐态共享的几何与遮罩参数，供正式卡片与骨架屏保持 1:1 对齐。
enum ExperimentalListCoverMetrics {
    static let standardSize = CGSize(width: 116, height: 87)
    static let fadeSize = CGSize(width: 136, height: 90)
    static let fadeTextLeading: CGFloat = 108

    static var fadeMask: LinearGradient {
        LinearGradient(stops: [
            .init(color: .black, location: 0.0),
            .init(color: .black.opacity(0.98), location: 0.38),
            .init(color: .black.opacity(0.52), location: 0.62),
            .init(color: .black.opacity(0.14), location: 0.78),
            .init(color: .black.opacity(0.03), location: 0.90),
            .init(color: .clear, location: 1.0)
        ], startPoint: .leading, endPoint: .trailing)
    }
}

/// 列表式作品卡片内容：上区展示标准或右渐隐封面与作品元数据，紧凑密度内嵌单行标签，详细密度在下区展开多行标签。
struct ExperimentalListWorkCardContent: View {
    let work: Work
    let coverURL: URL?
    var density: CardDensity = .detail
    var artworkBottomLeading: AnyView? = nil
    var artworkTopLeading: AnyView? = nil
    var cornerSourceCode: String? = nil
    var initialCoverImage: RemoteImageSeed? = nil
    var coverReloadToken: Int = 0
    var onLoadedCoverImage: (@MainActor (URL, UIImage) -> Void)? = nil
    var suppressesRawExternalTags = false
    var hidesLegacyUpdatedDate = false
    var hidesSourceBadgeInCard = false
    var appliesBlocklistBadge = false

    @Environment(UserReviewService.self) private var review: UserReviewService?
    @Environment(BlocklistStore.self) private var blocklist: BlocklistStore?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.workMenuArtworkTransition) private var artworkTransition
    @Environment(\.isDetachedCrossSiteOrigin) private var isDetachedOrigin
    @AppStorage(InteractionPreferencesKeys.listCoverEffect) private var storedCoverEffectRaw = ListCoverEffect.standard.rawValue

    private var coverEffect: ListCoverEffect {
        ListCoverEffect(rawValue: storedCoverEffectRaw) ?? .standard
    }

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

    private var markedProgress: ReviewProgress? {
        guard !work.isLocalImported else { return nil }
        if let mount = work.sourceMount {
            guard !ExternalSourceID.isDirectoryProvider(providerID: mount.providerID) else { return nil }
            return ExternalPersonalLibraryStore.shared.webWorkProgress(work)
        }
        guard !isDetachedOrigin else { return nil }
        if let snapshot = review?.snapshot(for: work.id) {
            return snapshot.progress
        }
        return work.progress.flatMap { ReviewProgress(rawValue: $0) }
    }

    private var isExternalSourceRemoved: Bool {
        guard let mount = work.sourceMount else { return false }
        return ExternalPersonalLibraryStore.shared.webWorkRecord(for: mount.identityKey)?.isSourceRemoved == true
    }

    private var isRevealedBlocked: Bool {
        appliesBlocklistBadge
            && (blocklist?.temporarilyRevealsBlocked ?? false)
            && (blocklist?.isBlocked(work) ?? false)
    }

    private var effectiveTagNames: [(name: String, isWeak: Bool)] {
        if work.sourceMount != nil {
            guard !suppressesRawExternalTags else { return [] }
            let genres = work.externalMetadata?.genres ?? []
            return genres.map { ($0, false) }
        }
        return work.visibleTags.map { ($0.name, $0.visibility == .weak) }
    }

    private var showsInlineCompactTags: Bool {
        density == .compact && (suppressesRawExternalTags || !effectiveTagNames.isEmpty)
    }

    private var showsBottomTagZone: Bool {
        density == .detail && (suppressesRawExternalTags || !effectiveTagNames.isEmpty)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            heroSection
            if showsBottomTagZone {
                tagZone
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: coverEffect)
    }

    // MARK: - 上半封面与信息区

    @ViewBuilder
    private var heroSection: some View {
        if coverEffect == .fade {
            ZStack(alignment: .leading) {
                heroCover
                heroInfo
                    .padding(.leading, ExperimentalListCoverMetrics.fadeTextLeading)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            HStack(alignment: .center, spacing: 10) {
                heroCover
                heroInfo
            }
        }
    }

    private var coverWidth: CGFloat {
        coverEffect == .fade ? ExperimentalListCoverMetrics.fadeSize.width : ExperimentalListCoverMetrics.standardSize.width
    }

    private var coverHeight: CGFloat {
        coverEffect == .fade ? ExperimentalListCoverMetrics.fadeSize.height : ExperimentalListCoverMetrics.standardSize.height
    }

    private var heroCover: some View {
        let artwork = RemoteImage(
            url: coverURL,
            contentMode: .fill,
            targetPointSize: CGSize(width: coverWidth * 2, height: coverHeight * 2),
            initialImage: initialCoverImage,
            reloadToken: coverReloadToken,
            fallbackImage: (suppressesRawExternalTags && coverURL == nil)
                ? nil
                : ExternalFallbackArtwork.cardFallbackImage(for: work, isSourceRemoved: isExternalSourceRemoved),
            crossfadeDuration: 0.2,
            onLoadedImage: onLoadedCoverImage
        )
        return Group {
            if coverEffect == .fade {
                artwork
                    .mask {
                        ExperimentalListCoverMetrics.fadeMask
                    }
            } else {
                Color(.secondarySystemBackground)
                    .overlay { artwork }
            }
        }
        .frame(width: coverWidth, height: coverHeight)
        .background {
            if let artworkTransition {
                WorkMenuArtworkAnchor(transition: artworkTransition, isPreview: false)
            }
        }
        .overlay(alignment: .topLeading) {
            if let artworkTopLeading {
                artworkTopLeading
                    .padding(4)
            } else if let progress = markedProgress {
                progressBadge(progress)
            }
        }
        .overlay(alignment: .bottomLeading) {
            if artworkBottomLeading != nil || isRevealedBlocked {
                HStack(spacing: 3) {
                    if let artworkBottomLeading {
                        artworkBottomLeading
                    }
                    if isRevealedBlocked {
                        Text("已屏蔽")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(NeiroTheme.mediaPrimary)
                            .lineLimit(1)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(NeiroTheme.mediaScrim, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    }
                }
                .padding(4)
                .allowsHitTesting(false)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func progressBadge(_ progress: ReviewProgress) -> some View {
        HStack(spacing: 2) {
            Image(systemName: progress.iconName)
                .font(.system(size: 8, weight: .semibold))
            Text(progress.localizedKey)
                .font(.system(size: 8.5, weight: .semibold))
        }
        .foregroundStyle(.white)
        .lineLimit(1)
        .fixedSize()
        .padding(.horizontal, 5)
        .padding(.vertical, 2)
        .background(NeiroTheme.accentCrimson, in: RoundedRectangle(cornerRadius: 4.5, style: .continuous))
        .padding(4)
    }

    private var heroInfo: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                HStack(spacing: 4) {
                    Text(work.cardDisplayId(hidesSourceBadge: hidesSourceBadgeInCard))
                        .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(NeiroTheme.accentText)
                        .lineLimit(1)
                    if let code = cornerSourceCode?.trimmingCharacters(in: .whitespacesAndNewlines), !code.isEmpty {
                        Text(verbatim: code)
                            .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(NeiroTheme.textTertiary)
                            .lineLimit(1)
                    }
                    if work.hasSubtitle == true {
                        Image(systemName: "captions.bubble.fill")
                            .font(.system(size: 9.5))
                            .foregroundStyle(NeiroTheme.accentText)
                    }
                }
                Spacer(minLength: 4)
                if let date = releaseShort {
                    Text(date)
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundStyle(NeiroTheme.textTertiary)
                        .lineLimit(1)
                }
            }

            if showsInlineCompactTags {
                VStack(alignment: .leading, spacing: 4) {
                    Text(work.title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(NeiroTheme.textPrimary)
                        .lineLimit(2)
                        .truncationMode(.tail)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    inlineCompactTagZone
                }
                .frame(maxHeight: .infinity, alignment: .center)
            } else {
                Spacer(minLength: 2)
                Text(work.title)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textPrimary)
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Spacer(minLength: 2)
            }

            HStack(spacing: 8) {
                creatorLine
                    .frame(maxWidth: .infinity, alignment: .leading)
                compactStats
            }
        }
        .frame(height: coverHeight, alignment: .topLeading)
    }

    @ViewBuilder
    private var creatorLine: some View {
        if suppressesRawExternalTags && (work.sourceMount != nil || work.isLocalImported) {
            NeiroSkeletonBlock(cornerRadius: 4)
                .frame(width: 96, height: 11)
        } else {
            let modelVAs = (work.vas ?? []).map(\.name)
            let effectiveVAs = modelVAs.isEmpty ? (isRichExternalWork ? (work.externalMetadata?.voiceActors ?? []) : []) : modelVAs
            let circleText = work.circleTitle.isEmpty ? (isRichExternalWork ? (work.externalMetadata?.circleName ?? "") : "") : work.circleTitle

            if !circleText.isEmpty || !effectiveVAs.isEmpty {
            // 仅限定在社团/声优独立安全区内横向滚动预览全名，不溢出遮挡封面或右侧指标。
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
                .font(.system(size: 10.5))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.trailing, 12)
            }
            .mask {
                LinearGradient(stops: [
                    .init(color: .black, location: 0.0),
                    .init(color: .black, location: 0.86),
                    .init(color: .clear, location: 1.0)
                ], startPoint: .leading, endPoint: .trailing)
            }
            }
        }
    }

    @ViewBuilder
    private var compactStats: some View {
        let effectiveRate = work.rateAverage2dp ?? (isRichExternalWork ? work.externalMetadata?.rating : nil)
        let effectiveDuration = work.duration ?? (isRichExternalWork ? work.externalMetadata?.totalDurationSeconds : nil)

        HStack(spacing: 6) {
            if let rate = effectiveRate, rate > 0 {
                HStack(spacing: 2) {
                    Image(systemName: "star.fill")
                        .font(.system(size: 8.5))
                        .foregroundStyle(NeiroTheme.starColor)
                    Text(String(format: "%.1f", rate))
                        .foregroundStyle(NeiroTheme.textSecondary)
                }
            }
            if let dur = effectiveDuration, dur > 0 {
                Text(formatDurationCompact(dur))
                    .foregroundStyle(NeiroTheme.textSecondary)
            }
            if let ageText = cardAgeLabel, let ageColor = cardAgeColor {
                Text(ageText.neiroLocalized)
                    .fontWeight(.semibold)
                    .foregroundStyle(ageColor)
            }
        }
        .font(.system(size: 10).monospacedDigit())
        .lineLimit(1)
        .fixedSize()
    }

    // MARK: - 精简内嵌与全量下置标签区

    @ViewBuilder
    private var inlineCompactTagZone: some View {
        Group {
            if suppressesRawExternalTags {
                HStack(spacing: 4) {
                    NeiroSkeletonBlock(cornerRadius: 4.5).frame(width: 44, height: 17)
                    NeiroSkeletonBlock(cornerRadius: 4.5).frame(width: 36, height: 17)
                    NeiroSkeletonBlock(cornerRadius: 4.5).frame(width: 40, height: 17)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                let candidateCounts = Array(Set([4, 3, 2, 1].map { min($0, effectiveTagNames.count) }))
                    .sorted(by: >)
                ViewThatFits(in: .horizontal) {
                    ForEach(candidateCounts, id: \.self) { count in
                        inlineTagRow(visibleCount: count)
                    }
                    if let first = effectiveTagNames.first {
                        HStack(spacing: 4) {
                            tagChip(first.name, isWeak: first.isWeak, inline: true, allowTruncate: true)
                            if effectiveTagNames.count > 1 {
                                extraCountChip(effectiveTagNames.count - 1, inline: true)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: suppressesRawExternalTags)
    }

    private func inlineTagRow(visibleCount: Int) -> some View {
        let visible = Array(effectiveTagNames.prefix(visibleCount))
        let extra = max(0, effectiveTagNames.count - visibleCount)
        return HStack(spacing: 4) {
            ForEach(Array(visible.enumerated()), id: \.offset) { _, item in
                tagChip(item.name, isWeak: item.isWeak, inline: true, allowTruncate: false)
            }
            if extra > 0 {
                extraCountChip(extra, inline: true)
            }
        }
        .fixedSize(horizontal: true, vertical: true)
    }

    private func extraCountChip(_ extra: Int, inline: Bool) -> some View {
        Text("+\(extra)")
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(NeiroTheme.textTertiary)
            .lineLimit(1)
            .padding(.horizontal, inline ? 5.5 : 6)
            .padding(.vertical, inline ? 1.5 : 2.5)
            .background(NeiroTheme.controlFill, in: RoundedRectangle(cornerRadius: 4.5, style: .continuous))
            .fixedSize()
    }

    private var tagZone: some View {
        Group {
            if suppressesRawExternalTags {
                ExternalWorkTagSkeletonRow()
            } else {
                FlowLayout(spacing: 5) {
                    ForEach(Array(effectiveTagNames.enumerated()), id: \.offset) { _, item in
                        tagChip(item.name, isWeak: item.isWeak, inline: false, allowTruncate: false)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: suppressesRawExternalTags)
    }

    private func tagChip(_ name: String, isWeak: Bool, inline: Bool, allowTruncate: Bool) -> some View {
        Text(name)
            .font(.system(size: 9.5, weight: .medium))
            .foregroundStyle(isWeak ? NeiroTheme.textTertiary : NeiroTheme.textSecondary)
            .lineLimit(1)
            .truncationMode(.tail)
            .fixedSize(horizontal: !allowTruncate, vertical: true)
            .padding(.horizontal, inline ? 5.5 : 6.5)
            .padding(.vertical, inline ? 1.5 : 2.5)
            .background(NeiroTheme.controlFill, in: RoundedRectangle(cornerRadius: inline ? 4.5 : 5, style: .continuous))
            .weakDottedUnderline(
                isActive: isWeak,
                color: NeiroTheme.textTertiary,
                horizontalPadding: 3
            )
    }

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
