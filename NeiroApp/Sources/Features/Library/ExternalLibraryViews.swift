import SwiftUI
import UIKit

// MARK: - 外源继续收听（左向封面渐隐 + 右下角纯文字站点缩写 + 点击单首直接播放）

struct ExternalContinueListeningSection: View {
    @Environment(FloatingPanelCoordinator.self) private var floatingPanel
    @Environment(\.asmrAPI) private var api
    @Environment(ExternalSourceRegistry.self) private var externalSources
    @Environment(ExternalSourcesSettings.self) private var externalSettings: ExternalSourcesSettings?

    @State private var selectedWebWork: Work?
    @State private var selectedDirectoryJump: ExternalDirectoryJumpTarget?
    @State private var didRunBackfill = false

    private let store = ExternalPersonalLibraryStore.shared
    private let player = AudioPlayerService.shared

    private var webItems: [LocalExternalWebWorkRecord] {
        store.continueListeningWebWorks(limit: 6)
    }

    private var treeItems: [LocalFileTreeTrackRecord] {
        store.continueListeningFileTreeTracks(scope: .external, limit: 6)
    }

    private enum MergedEntry: Identifiable {
        case web(LocalExternalWebWorkRecord)
        case tree(LocalFileTreeTrackRecord)

        var id: String {
            switch self {
            case .web(let w): return "w|\(w.identityKey)"
            case .tree(let t): return "t|\(t.trackIdentityKey)"
            }
        }

        var lastPlayedAt: Date {
            switch self {
            case .web(let w): return w.lastPlayedAt ?? .distantPast
            case .tree(let t): return t.lastPlayedAt ?? .distantPast
            }
        }
    }

    private var entries: [MergedEntry] {
        if player.isPlaybackSessionActive { return [] }
        let combined = webItems.map { MergedEntry.web($0) } + treeItems.map { MergedEntry.tree($0) }
        return Array(combined.sorted { $0.lastPlayedAt > $1.lastPlayedAt }.prefix(6))
    }

    var body: some View {
        Group {
            if !entries.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text("继续收听")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(NeiroTheme.textSecondary)
                        .padding(.horizontal, 4)

                    TimelineView(.periodic(from: .now, by: 30)) { timeline in
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 10) {
                                ForEach(entries) { entry in
                                    cardView(for: entry, referenceDate: timeline.date)
                                }
                            }
                            .padding(.horizontal, 2)
                        }
                    }
                }
            }
        }
        .navigationDestination(item: $selectedWebWork) { work in
            if let api {
                WorkDetailView(work: work, api: api, externalSources: externalSources)
            }
        }
        .navigationDestination(item: $selectedDirectoryJump) { jump in
            ExternalSourcesView(initialDirectoryJump: jump)
                .environment(\.sourceRequestContext, .external)
        }
        .task {
            guard !didRunBackfill else { return }
            didRunBackfill = true
            await ExternalDLsiteBackfillHelper.enrichMissingWebWorks(webItems)
        }
    }

    @ViewBuilder
    private func cardView(for entry: MergedEntry, referenceDate: Date) -> some View {
        switch entry {
        case .web(let web):
            let primary = web.catalogRJ ?? (web.title.isEmpty ? web.sourceBadge : web.title)
            let isRJ = web.catalogRJ != nil
            let cardWork = web.toWork()
            ExternalContinueListeningWebCard(
                web: web,
                cardWork: cardWork,
                primaryLabel: primary,
                isMonospace: isRJ,
                referenceDate: referenceDate,
                onTap: {
                    if web.isSourceRemoved {
                        presentRemovedPrompt(forWeb: web)
                    } else {
                        selectedWebWork = cardWork
                    }
                }
            )

        case .tree(let track):
            let card = fadeCardSurface(
                primaryLabel: track.trackTitle,
                isMonospace: false,
                date: track.isSourceRemoved ? nil : track.lastPlayedAt,
                referenceDate: referenceDate,
                removedOverrideText: track.isSourceRemoved ? NeiroLocalization.string("已移除") : nil,
                artworkURL: track.isSourceRemoved ? nil : track.artworkURLString.flatMap(URL.init(string:)),
                fallbackImage: ExternalFallbackArtwork.trackRowFallbackImage(for: track),
                siteCode: track.twoLetterCode
            )
            if let node = trackNodeStub(for: track) {
                card
                    .modifier(FileTreeTrackLongPressModifier(
                        scope: .external,
                        providerID: track.providerID,
                        instanceID: track.instanceID,
                        twoLetterCode: track.twoLetterCode,
                        directoryPath: track.directoryPath,
                        rawWorkKey: track.rawWorkKey,
                        node: node,
                        selfHostedWorkID: track.selfHostedWorkID,
                        subtitleLine: track.formattedMetaLine,
                        artworkURLString: track.artworkURLString,
                        isSourceRemoved: track.isSourceRemoved,
                        showsMarkingActions: !track.isSourceRemoved,
                        onOpenDirectory: (!track.isSourceRemoved ? { openDirectoryJump(for: track) } : nil),
                        removeRecordTitle: track.isSourceRemoved ? "清理" : "移除记录",
                        onRemoveRecord: {
                            if track.isSourceRemoved {
                                store.removeFileTreeTrack(scope: .external, trackIdentityKey: track.trackIdentityKey)
                            } else {
                                store.clearFileTreeTrackContinueListening(scope: .external, trackIdentityKey: track.trackIdentityKey)
                            }
                        },
                        onPrimaryTap: {
                            if track.isSourceRemoved {
                                presentRemovedPrompt(forTrack: track)
                            } else if !ExternalLibraryPlaybackHelper.playExternalTrack(track, registry: externalSources) {
                                openDirectoryJump(for: track)
                            }
                        }
                    ))
            } else {
                Button {
                    if track.isSourceRemoved {
                        presentRemovedPrompt(forTrack: track)
                    } else if !ExternalLibraryPlaybackHelper.playExternalTrack(track, registry: externalSources) {
                        openDirectoryJump(for: track)
                    }
                } label: {
                    card
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func trackNodeStub(for track: LocalFileTreeTrackRecord) -> TrackNode? {
        let lower = track.fileExt.lowercased()
        let isVideo = ["mp4", "mov", "m4v", "mkv", "webm", "avi", "flv"].contains(lower)
        return try? TrackNode(
            type: isVideo ? .video : .audio,
            title: track.trackTitle,
            hash: track.selfHostedTrackHash ?? track.rawTrackKey,
            mediaStreamUrl: track.mediaStreamUrl,
            size: track.fileSize,
            duration: track.durationSeconds,
            sourceTrackMount: SourceTrackMount(rawTrackKey: track.rawTrackKey),
            formatHint: track.fileExt.isEmpty ? nil : track.fileExt
        )
    }

    private func openDirectoryJump(for track: LocalFileTreeTrackRecord) {
        ExternalDirectoryJumpTarget.navigate(for: track, settings: externalSettings ?? .shared) {
            selectedDirectoryJump = $0
        }
    }

    private func fadeCardSurface(
        primaryLabel: String,
        isMonospace: Bool,
        date: Date?,
        referenceDate: Date,
        removedOverrideText: String?,
        artworkURL: URL?,
        fallbackImage: UIImage?,
        siteCode: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: primaryLabel)
                .font(isMonospace ? .system(.subheadline, design: .monospaced).weight(.bold) : .subheadline.weight(.bold))
                .foregroundStyle(NeiroTheme.textPrimary)
                .lineLimit(1)

            HStack(spacing: 6) {
                if let removedOverrideText {
                    Text(verbatim: removedOverrideText)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(NeiroTheme.accentText)
                        .lineLimit(1)
                } else if let date {
                    Text(verbatim: RelativeDateFormatterHelper.string(for: date, relativeTo: referenceDate))
                        .font(.caption2)
                        .foregroundStyle(NeiroTheme.textSecondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                if !siteCode.isEmpty {
                    Text(verbatim: siteCode)
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(NeiroTheme.textTertiary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.leading, 66)
        .padding(.trailing, 10)
        .frame(width: 176, height: 66, alignment: .leading)
        .background(alignment: .leading) {
            NeiroInsetGradientArtworkLayer(
                url: artworkURL,
                targetPointSize: CGSize(width: 164, height: 112),
                inset: 6,
                cornerRadius: 5,
                maxArtworkWidth: 82,
                widthRatio: 0.46,
                fallbackImage: fallbackImage
            )
            .environment(\.sourceRequestContext, .external)
        }
        .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        .neiroCardSurface(cornerRadius: 13)
        .contentShape(Rectangle())
    }

    private func presentRemovedPrompt(forWeb web: LocalExternalWebWorkRecord) {
        ExternalRemovedRecordConfirmation.present(
            title: web.title,
            isWebWork: true,
            floatingPanel: floatingPanel
        ) {
            store.removeWebWork(identityKey: web.identityKey)
        }
    }

    private func presentRemovedPrompt(forTrack track: LocalFileTreeTrackRecord) {
        ExternalRemovedRecordConfirmation.present(
            title: track.trackTitle,
            isWebWork: false,
            floatingPanel: floatingPanel
        ) {
            store.removeFileTreeTrack(scope: .external, trackIdentityKey: track.trackIdentityKey)
        }
    }
}

/// 1:1 对齐主站 `ContinueListeningCard`（图 1）：短按进详情/清已移除，长按弹出作品大图预览卡 + 锐利玻璃菜单，支持已移除作品崭新提示预览。
private struct ExternalContinueListeningWebCard: View {
    let web: LocalExternalWebWorkRecord
    let cardWork: Work
    let primaryLabel: String
    let isMonospace: Bool
    var referenceDate: Date = Date()
    let onTap: () -> Void

    @Environment(FloatingPanelCoordinator.self) private var floatingPanel
    @State private var isMenuPresented = false
    private let store = ExternalPersonalLibraryStore.shared

    var body: some View {
        cardSurface
            .neiroContextActivation(
                onOpen: onTap,
                minimumDuration: 0.35,
                onLongPress: {
                    NeiroHaptics.impact(.medium)
                    isMenuPresented = true
                }
            )
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(.default) { onTap() }
            .accessibilityAction(named: Text("更多操作")) { isMenuPresented = true }
            .neiroCompactPopover(
                isPresented: $isMenuPresented,
                preview: isMenuPresented ? AnyView(menuPreview) : nil,
                presentationStyle: .work,
                appearance: .compactActions
            ) {
                if isMenuPresented {
                    menuButtons
                }
            }
    }

    private var cardSurface: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: primaryLabel)
                .font(isMonospace ? .system(.subheadline, design: .monospaced).weight(.bold) : .subheadline.weight(.bold))
                .foregroundStyle(web.isSourceRemoved ? NeiroTheme.textSecondary : NeiroTheme.textPrimary)
                .lineLimit(1)

            HStack(spacing: 6) {
                if web.isSourceRemoved {
                    Text("已移除")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(NeiroTheme.accentText)
                        .lineLimit(1)
                } else if let date = web.lastPlayedAt {
                    Text(verbatim: RelativeDateFormatterHelper.string(for: date, relativeTo: referenceDate))
                        .font(.caption2)
                        .foregroundStyle(NeiroTheme.textSecondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                if !web.twoLetterCode.isEmpty {
                    Text(verbatim: web.twoLetterCode)
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(NeiroTheme.textTertiary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.leading, 66)
        .padding(.trailing, 10)
        .frame(width: 176, height: 66, alignment: .leading)
        .background(alignment: .leading) {
            NeiroInsetGradientArtworkLayer(
                url: web.isSourceRemoved ? nil : web.coverURLString.flatMap(URL.init(string:)),
                targetPointSize: CGSize(width: 164, height: 112),
                inset: 6,
                cornerRadius: 5,
                maxArtworkWidth: 82,
                widthRatio: 0.46,
                fallbackImage: ExternalFallbackArtwork.cardFallbackImage(for: cardWork, isSourceRemoved: web.isSourceRemoved)
            )
            .environment(\.sourceRequestContext, .external)
            .opacity(web.isSourceRemoved ? 0.68 : 1.0)
        }
        .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        .neiroCardSurface(cornerRadius: 13)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var menuPreview: some View {
        let removedBadge: AnyView? = web.isSourceRemoved
            ? AnyView(
                Text("已移除")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(NeiroTheme.accentCrimson, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            )
            : nil

        WorkCardContent(
            work: cardWork,
            coverURL: web.isSourceRemoved ? nil : web.coverURLString.flatMap(URL.init(string:)),
            density: .detail,
            artworkTopLeading: removedBadge,
            cornerSourceCode: web.twoLetterCode,
            showsFullTitle: true,
            isMenuPreview: true,
            hidesLegacyUpdatedDate: true,
            hidesSourceBadgeInCard: true
        )
        .environment(\.sourceRequestContext, .external)
        .padding(10)
        .frame(maxWidth: 320, alignment: .leading)
    }

    @ViewBuilder
    private var menuButtons: some View {
        if !web.isSourceRemoved {
            let isFav = web.isFavourite
            let entryKey = LocalPersonalPlaylistEntry(
                kind: .webWork(identityKey: web.identityKey),
                addedAt: .distantPast
            ).stableKey
            let isInPlaylist = store.playlistMembershipCount(for: entryKey, scope: .external) > 0
            NeiroMenuButton(isFav ? "取消收藏" : "收藏作品",
                            systemImage: isFav ? "heart.fill" : "heart",
                            trailingImage: true) {
                store.toggleWebWorkFavourite(cardWork)
                NeiroHaptics.impact(.light)
            }
            Divider()
            NeiroMenuButton(LocalizedStringKey(web.progress?.workMenuLocalizationKey ?? WorkContextAction.mark.title),
                            systemImage: web.progress?.iconName ?? WorkContextAction.mark.systemImage,
                            trailingImage: true) {
                floatingPanel.presentSheet(
                    LocalPersonalProgressSheet(target: .webWork(cardWork)),
                    detents: [.height(390), .medium]
                )
            }
            Divider()
            NeiroMenuButton(LocalizedStringKey(isInPlaylist ? "已加入播放列表" : WorkContextAction.addToPlaylist.title),
                            systemImage: isInPlaylist ? "rectangle.stack.fill" : WorkContextAction.addToPlaylist.systemImage,
                            trailingImage: true) {
                floatingPanel.presentSheet(
                    LocalPersonalAddToPlaylistSheet(
                        scope: .external,
                        entryKind: .webWork(identityKey: web.identityKey),
                        ensurePersistedRecord: { store.ensureWebWorkPersisted(cardWork) }
                    ),
                    detents: [.medium, .large]
                )
            }
            Divider()
        }
        NeiroMenuButton("复制标题", systemImage: "doc.on.doc", trailingImage: true) {
            ClipboardFeedback.copy(cardWork.title, message: "已复制标题")
        }
        if cardWork.hasFormalCatalogIdentity, let code = cardWork.copyableCatalogCode {
            Divider()
            NeiroMenuButton(LocalizedStringKey(cardWork.catalogCopyTitleKey),
                            systemImage: "number",
                            trailingImage: true) {
                ClipboardFeedback.copy(code, message: cardWork.catalogCopiedToastKey)
            }
        }
        Divider()
        NeiroMenuButton(web.isSourceRemoved ? "清理" : "移除记录",
                        systemImage: "trash",
                        role: .destructive,
                        trailingImage: true) {
            if web.isSourceRemoved {
                store.removeWebWork(identityKey: web.identityKey)
            } else {
                store.clearWebWorkContinueListening(identityKey: web.identityKey)
            }
        }
    }
}

// MARK: - 文件树单首共享区块（渐隐封面卡 + 无爱心 + 纯文字站点缩写 + 图5同款长按菜单）

struct FileTreeTracksLibrarySection: View {
    let scope: ExternalLibraryScope
    let tracks: [LocalFileTreeTrackRecord]
    var isManaging: Bool = false
    var selectedTrackIDs: Set<String> = []
    var showsSiteCode: Bool = true
    var showsProgressBadge: Bool = false
    var removeTrackTitle: LocalizedStringKey = "从列表移除"
    var onToggleSelect: ((LocalFileTreeTrackRecord) -> Void)? = nil
    var onOpenDirectory: ((LocalFileTreeTrackRecord) -> Void)? = nil
    var onRemoveTrack: ((LocalFileTreeTrackRecord) -> Void)? = nil
    let onOpenTrack: (LocalFileTreeTrackRecord) -> Void

    @Environment(FloatingPanelCoordinator.self) private var floatingPanel
    @Environment(\.sourceRequestContext) private var currentRequestContext
    private let store = ExternalPersonalLibraryStore.shared

    var body: some View {
        LazyVStack(spacing: 10) {
            ForEach(tracks) { track in
                rowView(for: track)
            }
        }
        .padding(.horizontal, 14)
    }

    @ViewBuilder
    private func rowView(for track: LocalFileTreeTrackRecord) -> some View {
        let isSelected = selectedTrackIDs.contains(track.trackIdentityKey)
        let card = trackFadeCard(for: track, isSelected: isSelected)

        if isManaging {
            Button {
                onToggleSelect?(track)
            } label: {
                card
            }
            .buttonStyle(.plain)
        } else if let node = trackNodeStub(for: track) {
            let removeHandler: (() -> Void)? = if track.isSourceRemoved {
                { store.removeFileTreeTrack(scope: scope, trackIdentityKey: track.trackIdentityKey) }
            } else if let onRemoveTrack {
                { onRemoveTrack(track) }
            } else {
                nil
            }
            card
                .modifier(FileTreeTrackLongPressModifier(
                    scope: scope,
                    providerID: track.providerID,
                    instanceID: track.instanceID,
                    twoLetterCode: track.twoLetterCode,
                    directoryPath: track.directoryPath,
                    rawWorkKey: track.rawWorkKey,
                    node: node,
                    selfHostedWorkID: track.selfHostedWorkID,
                    subtitleLine: track.formattedMetaLine,
                    artworkURLString: track.artworkURLString,
                    isSourceRemoved: track.isSourceRemoved,
                    showsMarkingActions: !track.isSourceRemoved,
                    onOpenDirectory: (!track.isSourceRemoved ? onOpenDirectory.map { handler in { handler(track) } } : nil),
                    removeRecordTitle: track.isSourceRemoved ? "清理" : removeTrackTitle,
                    onRemoveRecord: removeHandler,
                    onPrimaryTap: { onOpenTrack(track) }
                ))
        } else {
            Button {
                onOpenTrack(track)
            } label: {
                card
            }
            .buttonStyle(.plain)
        }
    }

    private func trackFadeCard(for track: LocalFileTreeTrackRecord, isSelected: Bool) -> some View {
        let meta = track.formattedMetaLine
        let showsTopProgress = !track.isSourceRemoved && showsProgressBadge && track.progress != nil
        return VStack(alignment: .leading, spacing: showsTopProgress || track.isSourceRemoved ? 4 : 6) {
            if track.isSourceRemoved {
                HStack(spacing: 8) {
                    Text("已移除")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(NeiroTheme.accentText)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if showsSiteCode && !track.twoLetterCode.isEmpty {
                        Text(verbatim: track.twoLetterCode)
                            .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(NeiroTheme.textTertiary)
                            .lineLimit(1)
                            .fixedSize()
                    }
                    Text("清理")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(NeiroTheme.textSecondary)
                        .lineLimit(1)
                }

                Text(track.trackTitle)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(NeiroTheme.textSecondary)
                    .lineLimit(1)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if showsTopProgress, let p = track.progress {
                HStack(spacing: 6) {
                    Text(p.localizedKey)
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 2)
                        .background(NeiroTheme.accentCrimson, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    Spacer(minLength: 4)
                    if showsSiteCode && !track.twoLetterCode.isEmpty {
                        Text(verbatim: track.twoLetterCode)
                            .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(NeiroTheme.textTertiary)
                            .lineLimit(1)
                            .fixedSize()
                    }
                }

                Text(track.trackTitle)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(NeiroTheme.textPrimary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                // 未标记进度且未移除时隐藏顶部空行，标题与目录行垂直居中排布，消除上半部分留白。
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(track.trackTitle)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(NeiroTheme.textPrimary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if showsSiteCode && !track.twoLetterCode.isEmpty {
                        Text(verbatim: track.twoLetterCode)
                            .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(NeiroTheme.textTertiary)
                            .lineLimit(1)
                            .fixedSize()
                    }
                }
            }

            HStack(spacing: 8) {
                if !track.directoryPath.isEmpty {
                    Text(track.directoryPath)
                        .font(.system(size: 10))
                        .foregroundStyle(track.isSourceRemoved ? NeiroTheme.textTertiary : NeiroTheme.infoText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: 4)
                if !meta.isEmpty {
                    Text(meta)
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundStyle(NeiroTheme.textTertiary)
                        .lineLimit(1)
                        .fixedSize()
                }
            }
        }
        .padding(.leading, 90)
        .padding(.trailing, 12)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .center)
        .frame(height: 86)
        .background(alignment: .leading) {
            NeiroInsetGradientArtworkLayer(
                url: track.isSourceRemoved ? nil : track.artworkURLString.flatMap(URL.init(string:)),
                targetPointSize: CGSize(width: 220, height: 172),
                inset: 6,
                cornerRadius: 7,
                maxArtworkWidth: 104,
                widthRatio: 0.38,
                fallbackImage: ExternalFallbackArtwork.trackRowFallbackImage(for: track)
            )
            .environment(\.sourceRequestContext, scope == .external ? .external : currentRequestContext)
            .opacity(track.isSourceRemoved ? 0.68 : 1.0)
        }
        .overlay(alignment: .bottomLeading) {
            if isManaging {
                ProgressSelectionIndicator(isSelected: isSelected)
                    .padding(6)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        .neiroCardSurface(cornerRadius: 13)
        .contentShape(Rectangle())
    }

    private func trackNodeStub(for track: LocalFileTreeTrackRecord) -> TrackNode? {
        let lower = track.fileExt.lowercased()
        let isVideo = ["mp4", "mov", "m4v", "mkv", "webm", "avi", "flv"].contains(lower)
        return try? TrackNode(
            type: isVideo ? .video : .audio,
            title: track.trackTitle,
            hash: track.selfHostedTrackHash ?? track.rawTrackKey,
            mediaStreamUrl: track.mediaStreamUrl,
            size: track.fileSize,
            duration: track.durationSeconds,
            sourceTrackMount: SourceTrackMount(rawTrackKey: track.rawTrackKey),
            formatHint: track.fileExt.isEmpty ? nil : track.fileExt
        )
    }
}

// MARK: - DLsite RJ 补全辅助（CF 未过盾外源作品安全复用现有通道）

enum ExternalDLsiteBackfillHelper {
    @MainActor
    static func enrichMissingWebWorks(_ records: [LocalExternalWebWorkRecord]) async {
        let candidates = records.filter { rec in
            guard !rec.isSourceRemoved,
                  let rj = rec.catalogRJ,
                  ExternalRJPattern.normalizedCatalogCode(rj) != nil else { return false }
            return (rec.coverURLString ?? "").isEmpty || rec.circleName.isEmpty || rec.genres.isEmpty
        }
        guard !candidates.isEmpty else { return }
        for rec in candidates.prefix(8) {
            if Task.isCancelled { return }
            guard let rj = rec.catalogRJ.flatMap(ExternalRJPattern.normalizedCatalogCode) else { continue }
            guard let product = try? await ExternalDLsiteMetadataClient.shared.richProduct(for: rj) else { continue }
            ExternalPersonalLibraryStore.shared.applyDLsiteEnrichment(
                identityKey: rec.identityKey,
                coverURLString: product.imageMainURL,
                title: product.workName,
                circleName: product.makerName,
                voiceActors: product.creaters?.voiceBy?.compactMap(\.name).filter { !$0.isEmpty },
                genres: product.genres?.compactMap(\.name).filter { !$0.isEmpty },
                rating: product.rateAverage2dp ?? product.rateAverage,
                durationSeconds: nil,
                ageLabel: product.ageCategoryString,
                releaseDate: product.registDate
            )
        }
    }
}

// MARK: - 外源我的收藏（右上角单击互换网页作品与目录单曲，各自独立分页）

struct ExternalFavouritesView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.asmrAPI) private var api
    @Environment(AuthSession.self) private var auth
    @Environment(UserLibraryService.self) private var library
    @Environment(ExternalSourceRegistry.self) private var externalSources
    @Environment(ExternalSourcesSettings.self) private var externalSettings: ExternalSourcesSettings?
    @Environment(FloatingPanelCoordinator.self) private var floatingPanel

    @State private var contentMode: LibraryContentMode = .works
    @State private var didSelectInitialMode = false
    @State private var page: Int = 1
    @State private var pageSize: Int = 20
    @State private var trackPage: Int = 1
    @State private var trackPageSize: Int = 20
    @State private var selectedWork: Work?
    @State private var selectedDirectoryJump: ExternalDirectoryJumpTarget?
    @State private var didEnrichOnAppear = false

    private let store = ExternalPersonalLibraryStore.shared

    private func coverURLMap(for works: [Work]) -> [Int: URL] {
        var map: [Int: URL] = [:]
        for w in works {
            if let u = w.sourceMount?.coverURL {
                map[w.id] = u
            }
        }
        return map
    }

    var body: some View {
        let allWebRecords = store.favouriteWebWorks()
        let allTracks = store.favouriteFileTreeTracks(scope: .external)
        let isMixed = !allWebRecords.isEmpty && !allTracks.isEmpty
        let effectiveMode: LibraryContentMode = isMixed ? contentMode : (!allTracks.isEmpty ? .tracks : .works)
        let webSlice = LibrarySingleKindSlice.slice(allWebRecords, page: page, pageSize: pageSize)
        let trackSlice = LibrarySingleKindSlice.slice(allTracks, page: trackPage, pageSize: trackPageSize)
        let pageWebWorks = webSlice.items.map { $0.toWork() }

        PagedScrollView(
            page: "\(effectiveMode.rawValue)|\(page)|\(pageSize)|\(trackPage)|\(trackPageSize)",
            showsQuickScrollButtons: true,
            topOverscrollPolicy: .bounded(maxDistance: 52)
        ) {
            VStack(spacing: 0) {
                Color.clear.frame(height: TransparentHeaderStyle.secondary.slotHeight)
                NeiroSkeletonCrossfade(isLoading: store.isRestoringSnapshot) {
                    if effectiveMode == .tracks {
                        DirectoryTracksSkeleton(count: 4)
                    } else {
                        WorkGridSkeleton(itemCount: 4)
                            .padding(.horizontal, 14)
                    }
                } content: {
                    if effectiveMode == .tracks {
                        if trackSlice.totalCount == 0 {
                            EmptyStateView(
                                title: "暂无目录单曲",
                                systemImage: "music.note",
                                message: "收藏的目录单曲将汇总在这里"
                            )
                            .frame(maxWidth: .infinity, minHeight: 280)
                        } else {
                            VStack(alignment: .leading, spacing: 16) {
                                FileTreeTracksLibrarySection(
                                    scope: .external,
                                    tracks: trackSlice.items,
                                    onOpenDirectory: { track in
                                        ExternalDirectoryJumpTarget.navigate(for: track, settings: externalSettings ?? .shared) {
                                            selectedDirectoryJump = $0
                                        }
                                    },
                                    onOpenTrack: { track in
                                        if track.isSourceRemoved {
                                            confirmRemoveDeadTrack(track)
                                        } else if !ExternalLibraryPlaybackHelper.playExternalTrack(track, registry: externalSources) {
                                            ExternalDirectoryJumpTarget.navigate(for: track, settings: externalSettings ?? .shared) {
                                                selectedDirectoryJump = $0
                                            }
                                        }
                                    }
                                )

                                NumericPaginationBar(
                                    page: $trackPage,
                                    totalPages: trackSlice.totalPages,
                                    pageSize: $trackPageSize,
                                    totalCount: trackSlice.totalCount
                                )
                                .padding(.horizontal, 14)
                            }
                            .id("ext-fav-tracks-\(trackPage)-\(trackPageSize)")
                        }
                    } else {
                        if webSlice.totalCount == 0 {
                            EmptyStateView(
                                title: "暂无收藏作品",
                                systemImage: "heart",
                                message: "在外源作品或文件树曲目上收藏即可加入"
                            )
                            .frame(maxWidth: .infinity, minHeight: 280)
                        } else {
                            VStack(alignment: .leading, spacing: 16) {
                                MasonryWorkGrid(
                                    works: pageWebWorks,
                                    coverURLs: coverURLMap(for: pageWebWorks),
                                    onTapWork: { work in
                                        selectedWork = work
                                    },
                                    onContextAction: { work, action in
                                        WorkContextActionRouter(
                                            auth: auth,
                                            library: library,
                                            floatingPanel: floatingPanel,
                                            onLogin: {}
                                        ).handle(work, action)
                                    },
                                    favouriteLabel: { work in
                                        let router = WorkContextActionRouter(
                                            auth: auth, library: library, floatingPanel: floatingPanel, onLogin: {}
                                        )
                                        return (router.favouriteTitle(for: work), router.favouriteImage(for: work), false)
                                    },
                                    appliesBlocklist: false,
                                    showsBlockedNotice: false,
                                    hidesLegacyUpdatedDate: true,
                                    hidesSourceBadgeInCard: true,
                                    cornerSourceCodeForWork: { work in
                                        work.sourceMount.map {
                                            ExternalSourceID.twoLetterCode(providerID: $0.providerID, instanceID: $0.instanceID)
                                        }
                                    }
                                )
                                .padding(.horizontal, 14)

                                NumericPaginationBar(
                                    page: $page,
                                    totalPages: webSlice.totalPages,
                                    pageSize: $pageSize,
                                    totalCount: webSlice.totalCount
                                )
                                .padding(.horizontal, 14)
                            }
                            .id("ext-fav-webs-\(page)-\(pageSize)")
                        }
                    }
                }
            }
            .miniPlayerContentPadding()
        }
        .transparentHeader(.secondary, NeiroLocalization.string("我的收藏"), onBack: { dismiss() }) {
            if isMixed {
                CatalogContentModeToggleButton(mode: $contentMode)
            }
        }
        .background(NeiroTheme.background)
        .onChange(of: webSlice.totalPages) { _, newTotal in
            let clamped = max(1, newTotal)
            if page > clamped { page = clamped }
        }
        .onChange(of: trackSlice.totalPages) { _, newTotal in
            let clamped = max(1, newTotal)
            if trackPage > clamped { trackPage = clamped }
        }
        .navigationDestination(item: $selectedWork) { work in
            if let api {
                WorkDetailView(work: work, api: api, externalSources: externalSources)
            }
        }
        .navigationDestination(item: $selectedDirectoryJump) { jump in
            ExternalSourcesView(initialDirectoryJump: jump)
                .environment(\.sourceRequestContext, .external)
        }
        .task {
            if !didSelectInitialMode {
                didSelectInitialMode = true
                if store.favouriteWebWorks().isEmpty && !store.favouriteFileTreeTracks(scope: .external).isEmpty {
                    contentMode = .tracks
                }
            }
            guard !didEnrichOnAppear else { return }
            didEnrichOnAppear = true
            await ExternalDLsiteBackfillHelper.enrichMissingWebWorks(store.favouriteWebWorks())
        }
    }

    private func confirmRemoveDeadTrack(_ track: LocalFileTreeTrackRecord) {
        ExternalRemovedRecordConfirmation.present(
            title: track.trackTitle,
            isWebWork: false,
            floatingPanel: floatingPanel
        ) {
            store.removeFileTreeTrack(scope: .external, trackIdentityKey: track.trackIdentityKey)
        }
    }
}

// MARK: - 外源我的进度（1:1 居中进度条、主站管理栏、原位复选框）

struct ExternalMyProgressView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.asmrAPI) private var api
    @Environment(AuthSession.self) private var auth
    @Environment(UserLibraryService.self) private var library
    @Environment(ExternalSourceRegistry.self) private var externalSources
    @Environment(ExternalSourcesSettings.self) private var externalSettings: ExternalSourcesSettings?
    @Environment(FloatingPanelCoordinator.self) private var floatingPanel
    @AppStorage(InteractionPreferencesKeys.workCardLayoutMode) private var storedLayoutModeRaw = WorkCardLayoutMode.grid.rawValue
    @AppStorage(InteractionPreferencesKeys.cardTagDensity) private var storedDensityRaw = CardDensity.detail.rawValue

    @State private var contentMode: LibraryContentMode = .works
    @State private var didSelectInitialMode = false
    @State private var filter: ReviewProgress = .marked
    @State private var webSortOrder: ExternalWebWorkSortOrder = .markedAt
    @State private var trackSortOrder: FileTreeTrackSortOrder = .markedAt
    @State private var descendingOrder = true
    @State private var page: Int = 1
    @State private var pageSize: Int = 20
    @State private var trackPage: Int = 1
    @State private var trackPageSize: Int = 20
    @State private var isManaging = false
    @State private var selectedWebIDs: Set<String> = []
    @State private var selectedTrackIDs: Set<String> = []
    @State private var selectedWork: Work?
    @State private var selectedDirectoryJump: ExternalDirectoryJumpTarget?
    @State private var showSelectionMenu = false
    @State private var showBatchProgressMenu = false
    @State private var scrollTracker = NeiroScrollOffsetTracker()

    private let store = ExternalPersonalLibraryStore.shared

    private var allWebRecords: [LocalExternalWebWorkRecord] {
        store.progressWebWorks(for: filter, sortOrder: webSortOrder, ascending: !descendingOrder)
    }

    private var allTreeTracks: [LocalFileTreeTrackRecord] {
        store.progressFileTreeTracks(scope: .external, for: filter, sortOrder: trackSortOrder, ascending: !descendingOrder)
    }

    private var webSlice: LibrarySingleKindSlice<LocalExternalWebWorkRecord> {
        LibrarySingleKindSlice.slice(allWebRecords, page: page, pageSize: pageSize)
    }

    private var trackSlice: LibrarySingleKindSlice<LocalFileTreeTrackRecord> {
        LibrarySingleKindSlice.slice(allTreeTracks, page: trackPage, pageSize: trackPageSize)
    }

    private var webRecords: [LocalExternalWebWorkRecord] { webSlice.items }
    private var webWorks: [Work] { webRecords.map { $0.toWork() } }
    private var treeTracks: [LocalFileTreeTrackRecord] { trackSlice.items }
    private var totalSelectedCount: Int { effectiveMode == .tracks ? selectedTrackIDs.count : selectedWebIDs.count }

    private var coverURLMap: [Int: URL] {
        var map: [Int: URL] = [:]
        for w in webWorks {
            if let u = w.sourceMount?.coverURL { map[w.id] = u }
        }
        return map
    }

    private var hasAnyMarkedWebs: Bool { store.hasAnyProgressWebWorks }
    private var hasAnyMarkedTracks: Bool { store.hasAnyProgressFileTreeTracks(scope: .external) }
    private var isMixedModes: Bool { hasAnyMarkedWebs && hasAnyMarkedTracks }
    private var effectiveMode: LibraryContentMode {
        isMixedModes ? contentMode : (hasAnyMarkedTracks ? .tracks : .works)
    }

    var body: some View {
        let activeMode = effectiveMode
        let currentTotalCount = activeMode == .tracks ? trackSlice.totalCount : webSlice.totalCount
        PagedScrollView(
            page: "\(activeMode.rawValue)|\(filter.rawValue)|\(webSortOrder.rawValue)|\(trackSortOrder.rawValue)|\(descendingOrder ? 1 : 0)|\(page)|\(pageSize)|\(trackPage)|\(trackPageSize)",
            showsQuickScrollButtons: true,
            topOverscrollPolicy: .bounded(maxDistance: 52),
            scrollTracker: scrollTracker
        ) {
            VStack(spacing: 0) {
                Color.clear.frame(height: (TransparentHeaderStyle.secondary.slotHeight
                                           + TransparentHeaderStyle.secondary.contentHeight) / 2)
                filterBar
                    .modifier(NeiroScrollFadeOutModifier(tracker: scrollTracker, fadeStart: 6, fadeEnd: 26))
                sortAndBatchRow
                    .modifier(NeiroScrollFadeOutModifier(tracker: scrollTracker, fadeStart: 30, fadeEnd: 50))
                if isManaging {
                    managementBar
                        .padding(.horizontal, 16)
                        .padding(.top, 8)
                        .padding(.bottom, 6)
                }
                Color.clear.frame(height: 16)
                if store.isRestoringSnapshot {
                    if activeMode == .tracks {
                        DirectoryTracksSkeleton(count: 4, showsProgressBadge: true)
                    } else {
                        WorkGridSkeleton(itemCount: 4)
                            .padding(.horizontal, 14)
                    }
                } else if currentTotalCount == 0 {
                    EmptyStateView(
                        title: activeMode == .tracks ? "暂无目录单曲" : "暂无标记作品",
                        systemImage: activeMode == .tracks ? "music.note" : filter.iconName,
                        message: "换个进度标签试试"
                    )
                    .frame(maxWidth: .infinity, minHeight: 260)
                } else if activeMode == .tracks {
                    VStack(alignment: .leading, spacing: 16) {
                        FileTreeTracksLibrarySection(
                            scope: .external,
                            tracks: treeTracks,
                            isManaging: isManaging,
                            selectedTrackIDs: selectedTrackIDs,
                            showsProgressBadge: true,
                            onToggleSelect: { track in
                                if selectedTrackIDs.contains(track.trackIdentityKey) {
                                    selectedTrackIDs.remove(track.trackIdentityKey)
                                } else {
                                    selectedTrackIDs.insert(track.trackIdentityKey)
                                }
                            },
                            onOpenDirectory: { track in
                                ExternalDirectoryJumpTarget.navigate(for: track, settings: externalSettings ?? .shared) {
                                    selectedDirectoryJump = $0
                                }
                            },
                            onOpenTrack: { track in
                                if track.isSourceRemoved {
                                    ExternalRemovedRecordConfirmation.present(
                                        title: track.trackTitle,
                                        isWebWork: false,
                                        floatingPanel: floatingPanel
                                    ) {
                                        store.removeFileTreeTrack(scope: .external, trackIdentityKey: track.trackIdentityKey)
                                    }
                                } else if !ExternalLibraryPlaybackHelper.playExternalTrack(track, registry: externalSources) {
                                    ExternalDirectoryJumpTarget.navigate(for: track, settings: externalSettings ?? .shared) {
                                        selectedDirectoryJump = $0
                                    }
                                }
                            }
                        )

                        NumericPaginationBar(
                            page: $trackPage,
                            totalPages: trackSlice.totalPages,
                            pageSize: $trackPageSize,
                            totalCount: trackSlice.totalCount
                        )
                        .padding(.horizontal, 14)
                    }
                    .id("ext-prog-tracks-\(filter.rawValue)-\(trackSortOrder.rawValue)-\(descendingOrder ? 1 : 0)-\(trackPage)-\(trackPageSize)-\(isManaging ? 1 : 0)")
                } else {
                    VStack(alignment: .leading, spacing: 16) {
                        webSection

                        NumericPaginationBar(
                            page: $page,
                            totalPages: webSlice.totalPages,
                            pageSize: $pageSize,
                            totalCount: webSlice.totalCount
                        )
                        .padding(.horizontal, 14)
                    }
                    .id("ext-prog-webs-\(filter.rawValue)-\(webSortOrder.rawValue)-\(descendingOrder ? 1 : 0)-\(page)-\(pageSize)-\(isManaging ? 1 : 0)")
                }
            }
            .miniPlayerContentPadding()
        }
        .transparentHeader(.secondary, NeiroLocalization.string("我的进度"), onBack: { dismiss() }) {
            if isMixedModes {
                CatalogContentModeToggleButton(mode: $contentMode) {
                    isManaging = false
                    selectedWebIDs.removeAll()
                    selectedTrackIDs.removeAll()
                }
            }
        } subbar: {
            NeiroDockedTransitionHost(
                tracker: scrollTracker,
                dockStart: 28,
                dockEnd: 46
            ) {
                stickyCompactBar
            }
        }
        .background(NeiroTheme.background)
        .onChange(of: filter) { _, _ in
            page = 1
            trackPage = 1
            selectedWebIDs.removeAll()
            selectedTrackIDs.removeAll()
        }
        .onChange(of: descendingOrder) { _, _ in
            page = 1
            trackPage = 1
            selectedWebIDs.removeAll()
            selectedTrackIDs.removeAll()
        }
        .onChange(of: webSortOrder) { _, _ in
            page = 1
            selectedWebIDs.removeAll()
        }
        .onChange(of: trackSortOrder) { _, _ in
            trackPage = 1
            selectedTrackIDs.removeAll()
        }
        .onChange(of: page) { _, _ in
            selectedWebIDs.removeAll()
        }
        .onChange(of: trackPage) { _, _ in
            selectedTrackIDs.removeAll()
        }
        .onChange(of: pageSize) { _, _ in
            selectedWebIDs.removeAll()
        }
        .onChange(of: trackPageSize) { _, _ in
            selectedTrackIDs.removeAll()
        }
        .onChange(of: webSlice.totalPages) { _, newTotal in
            let clamped = max(1, newTotal)
            if page > clamped { page = clamped }
        }
        .onChange(of: trackSlice.totalPages) { _, newTotal in
            let clamped = max(1, newTotal)
            if trackPage > clamped { trackPage = clamped }
        }
        .onAppear {
            if !didSelectInitialMode {
                didSelectInitialMode = true
                if allWebRecords.isEmpty && !allTreeTracks.isEmpty {
                    contentMode = .tracks
                }
            }
        }
        .navigationDestination(item: $selectedWork) { work in
            if let api {
                WorkDetailView(work: work, api: api, externalSources: externalSources)
            }
        }
        .navigationDestination(item: $selectedDirectoryJump) { jump in
            ExternalSourcesView(initialDirectoryJump: jump)
                .environment(\.sourceRequestContext, .external)
        }
    }

    private var filterBar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                filterPills
            }
            .fixedSize(horizontal: true, vertical: false)
            .frame(maxWidth: .infinity, alignment: .center)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    filterPills
                }
                .padding(.horizontal, 14)
            }
        }
        .padding(.vertical, 8)
    }

    private var filterPills: some View {
        ForEach(ReviewProgress.allCases) { p in
            let active = filter == p
            Button {
                guard !active else { return }
                filter = p
            } label: {
                Text(p.localizedKey)
                    .neiroSelection(isSelected: active)
            }
            .buttonStyle(.plain)
            .frame(height: 44)
            .contentShape(Rectangle())
        }
    }

    private var stickyCompactBar: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(ReviewProgress.allCases) { p in
                        let selected = p == filter
                        Button {
                            guard !selected else { return }
                            filter = p
                        } label: {
                            Text(p.localizedKey)
                                .font(.system(size: 11.5, weight: selected ? .semibold : .medium))
                                .foregroundStyle(selected ? .white : NeiroTheme.textSecondary)
                                .padding(.horizontal, 7.5)
                                .padding(.vertical, 3)
                                .background(
                                    selected ? NeiroTheme.accentCrimson : NeiroTheme.controlFill,
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                )
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            sortOrderMenu(isCompact: true)

            ProgressSortActionButtons(
                isAscending: !descendingOrder,
                isManaging: isManaging,
                isCompact: true,
                onToggleSort: {
                    descendingOrder.toggle()
                },
                onToggleManage: {
                    isManaging.toggle()
                    if !isManaging {
                        selectedWebIDs.removeAll()
                        selectedTrackIDs.removeAll()
                    }
                }
            )
        }
        .frame(height: 28)
        .padding(.horizontal, 14)
        .padding(.top, -14)
        .padding(.bottom, 4)
    }

    private var sortAndBatchRow: some View {
        HStack(spacing: 12) {
            sortOrderMenu(isCompact: false)
            Spacer(minLength: 4)
            if isManaging {
                Text("已选 \(totalSelectedCount) 部")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(NeiroTheme.textSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            ProgressSortActionButtons(
                isAscending: !descendingOrder,
                isManaging: isManaging,
                isCompact: false,
                onToggleSort: {
                    descendingOrder.toggle()
                },
                onToggleManage: {
                    isManaging.toggle()
                    if !isManaging {
                        selectedWebIDs.removeAll()
                        selectedTrackIDs.removeAll()
                    }
                }
            )
        }
        .padding(.horizontal, 16)
    }

    @ViewBuilder
    private func sortOrderMenu(isCompact: Bool) -> some View {
        if effectiveMode == .tracks {
            NeiroCompactMenu(minHitWidth: 0, minHitHeight: isCompact ? 28 : 44) {
                ForEach(FileTreeTrackSortOrder.allCases) { option in
                    NeiroMenuButton(LocalizedStringKey(option.label), isSelected: trackSortOrder == option) {
                        trackSortOrder = option
                        descendingOrder = !option.defaultAscending
                    }
                    if option != FileTreeTrackSortOrder.allCases.last {
                        Divider().padding(.horizontal, 14)
                    }
                }
            } label: {
                sortOrderMenuLabel(titleKey: trackSortOrder.label, isCompact: isCompact)
            }
            .fixedSize(horizontal: isCompact, vertical: false)
        } else {
            NeiroCompactMenu(minHitWidth: 0, minHitHeight: isCompact ? 28 : 44) {
                ForEach(ExternalWebWorkSortOrder.allCases) { option in
                    NeiroMenuButton(LocalizedStringKey(option.label), isSelected: webSortOrder == option) {
                        webSortOrder = option
                        descendingOrder = !option.defaultAscending
                    }
                    if option != ExternalWebWorkSortOrder.allCases.last {
                        Divider().padding(.horizontal, 14)
                    }
                }
            } label: {
                sortOrderMenuLabel(titleKey: webSortOrder.label, isCompact: isCompact)
            }
            .fixedSize(horizontal: isCompact, vertical: false)
        }
    }

    private func sortOrderMenuLabel(titleKey: String, isCompact: Bool) -> some View {
        Group {
            if isCompact {
                HStack(spacing: 3) {
                    Text(LocalizedStringKey(titleKey))
                        .font(.system(size: 11.5, weight: .medium))
                        .lineLimit(1)
                        .fixedSize()
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8.5, weight: .semibold))
                }
                .foregroundStyle(NeiroTheme.textSecondary)
                .padding(.horizontal, 4)
                .frame(height: 28)
            } else {
                HStack(spacing: 6) {
                    Text(LocalizedStringKey(titleKey))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                    Image(systemName: "chevron.down")
                        .font(.caption2)
                }
                .font(.subheadline)
                .foregroundStyle(NeiroTheme.textPrimary)
                .frame(minHeight: 44)
            }
        }
        .contentShape(Rectangle())
    }

    private var managementBar: some View {
        HStack(spacing: 8) {
            Button("选择") {
                showSelectionMenu = true
            }
            .buttonStyle(ProgressManagementActionStyle())
            .neiroCompactPopover(isPresented: $showSelectionMenu) {
                NeiroMenuButton("全选本页") {
                    if effectiveMode == .tracks {
                        selectedTrackIDs = Set(treeTracks.map(\.trackIdentityKey))
                    } else {
                        selectedWebIDs = Set(webRecords.map(\.identityKey))
                    }
                }
                NeiroMenuButton("全选当前进度") {
                    if effectiveMode == .tracks {
                        selectedTrackIDs = Set(allTreeTracks.map(\.trackIdentityKey))
                    } else {
                        selectedWebIDs = Set(allWebRecords.map(\.identityKey))
                    }
                }
                Divider().padding(.horizontal, 14)
                NeiroMenuButton("取消全部选择") {
                    selectedWebIDs.removeAll()
                    selectedTrackIDs.removeAll()
                }
            }

            Button("修改进度") {
                showBatchProgressMenu = true
            }
            .buttonStyle(ProgressManagementActionStyle())
            .disabled(totalSelectedCount == 0)
            .neiroCompactPopover(isPresented: $showBatchProgressMenu) {
                ForEach(ReviewProgress.allCases) { target in
                    NeiroMenuButton(target.localizedKey, systemImage: target.iconName) {
                        applyBatchProgress(target)
                    }
                    Divider().padding(.horizontal, 14)
                }
                NeiroMenuButton("清除标记", systemImage: "xmark.circle") {
                    applyBatchProgress(nil)
                }
            }

            Button("加入列表") {
                addSelectedToPlaylist()
            }
            .buttonStyle(ProgressManagementActionStyle())
            .disabled(totalSelectedCount == 0)
        }
    }

    @ViewBuilder
    private var webSection: some View {
        let effectiveLayout = WorkCardLayoutMode(rawValue: storedLayoutModeRaw) ?? .grid
        let effectiveDensity = CardDensity(rawValue: storedDensityRaw) ?? .detail
        Group {
            if isManaging {
                Group {
                    if effectiveLayout == .list {
                        LazyVStack(spacing: 16) {
                            ForEach(webRecords) { rec in
                                let work = rec.toWork()
                                let isSel = selectedWebIDs.contains(rec.identityKey)
                                Button { toggleWebSelection(rec.identityKey) } label: {
                                    ExperimentalListWorkCardContent(
                                        work: work,
                                        coverURL: coverURLMap[work.id],
                                        density: effectiveDensity,
                                        artworkBottomLeading: AnyView(ProgressSelectionIndicator(isSelected: isSel).padding(6)),
                                        cornerSourceCode: rec.twoLetterCode,
                                        hidesLegacyUpdatedDate: true,
                                        hidesSourceBadgeInCard: true
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    } else {
                        DualColumnLazyMasonry(
                            items: webWorks,
                            id: \.id,
                            columns: 2,
                            spacing: 12,
                            estimatedHeightWeight: { DualColumnLazyMasonry<Work, Int, EmptyView>.estimatedWorkCardWeight(for: $0, density: effectiveDensity) }
                        ) { work in
                            let key = work.sourceMount?.identityKey ?? ""
                            let isSel = selectedWebIDs.contains(key)
                            Button { toggleWebSelection(key) } label: {
                                WorkCardContent(
                                    work: work,
                                    coverURL: coverURLMap[work.id],
                                    density: effectiveDensity,
                                    artworkBottomLeading: AnyView(ProgressSelectionIndicator(isSelected: isSel).padding(6)),
                                    cornerSourceCode: work.sourceMount.map {
                                        ExternalSourceID.twoLetterCode(providerID: $0.providerID, instanceID: $0.instanceID)
                                    },
                                    hidesLegacyUpdatedDate: true,
                                    hidesSourceBadgeInCard: true
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.horizontal, 14)
            } else {
                MasonryWorkGrid(
                    works: webWorks,
                    coverURLs: coverURLMap,
                    onTapWork: { selectedWork = $0 },
                    onContextAction: { work, action in
                        WorkContextActionRouter(
                            auth: auth, library: library, floatingPanel: floatingPanel, onLogin: {}
                        ).handle(work, action)
                    },
                    favouriteLabel: { work in
                        let router = WorkContextActionRouter(
                            auth: auth, library: library, floatingPanel: floatingPanel, onLogin: {}
                        )
                        return (router.favouriteTitle(for: work), router.favouriteImage(for: work), false)
                    },
                    appliesBlocklist: false,
                    showsBlockedNotice: false,
                    hidesLegacyUpdatedDate: true,
                    hidesSourceBadgeInCard: true,
                    cornerSourceCodeForWork: { work in
                        work.sourceMount.map {
                            ExternalSourceID.twoLetterCode(providerID: $0.providerID, instanceID: $0.instanceID)
                        }
                    }
                )
                .padding(.horizontal, 14)
            }
        }
    }

    private func toggleWebSelection(_ key: String) {
        if selectedWebIDs.contains(key) { selectedWebIDs.remove(key) } else { selectedWebIDs.insert(key) }
    }

    private func applyBatchProgress(_ target: ReviewProgress?) {
        if effectiveMode == .tracks {
            for tr in allTreeTracks where selectedTrackIDs.contains(tr.trackIdentityKey) {
                if let node = try? TrackNode(type: .audio, title: tr.trackTitle, hash: tr.rawTrackKey, mediaStreamUrl: tr.mediaStreamUrl, sourceTrackMount: SourceTrackMount(rawTrackKey: tr.rawTrackKey)) {
                    store.setFileTreeTrackProgress(
                        scope: .external, providerID: tr.providerID, instanceID: tr.instanceID,
                        twoLetterCode: tr.twoLetterCode, directoryPath: tr.directoryPath,
                        rawWorkKey: tr.rawWorkKey, node: node, progress: target,
                        selfHostedWorkID: nil, artworkURLString: tr.artworkURLString
                    )
                }
            }
            selectedTrackIDs.removeAll()
        } else {
            for rec in allWebRecords where selectedWebIDs.contains(rec.identityKey) {
                store.setWebWorkProgress(target, for: rec.toWork())
            }
            selectedWebIDs.removeAll()
        }
        isManaging = false
        NeiroHaptics.notification(.success)
    }

    private func addSelectedToPlaylist() {
        let kinds: [LocalPersonalPlaylistEntry.Kind]
        if effectiveMode == .tracks {
            kinds = selectedTrackIDs.sorted().map { .fileTreeTrack(identityKey: $0) }
        } else {
            for rec in allWebRecords where selectedWebIDs.contains(rec.identityKey) {
                store.ensureWebWorkPersisted(rec.toWork())
            }
            kinds = selectedWebIDs.sorted().map { .webWork(identityKey: $0) }
        }
        guard !kinds.isEmpty else { return }
        floatingPanel.presentSheet(
            LocalPersonalAddToPlaylistSheet(
                scope: .external,
                entryKinds: kinds,
                onCompleted: {
                    selectedWebIDs.removeAll()
                    selectedTrackIDs.removeAll()
                    isManaging = false
                }
            ),
            detents: [.medium, .large]
        )
    }
}

// MARK: - 外源 / 自建文件树本地播放列表（1:1 主站新建、编辑、管理、作品卡片样式）

struct LocalPersonalPlaylistsView: View {
    let scope: ExternalLibraryScope
    @Environment(\.dismiss) private var dismiss
    @Environment(FloatingPanelCoordinator.self) private var floatingPanel
    @State private var page: Int = 1
    @State private var pageSize: Int = 20

    private let store = ExternalPersonalLibraryStore.shared
    private var playlists: [LocalPersonalPlaylist] { store.playlists(for: scope) }

    var body: some View {
        let totalCount = playlists.count
        let totalPages = Pagination.pageCount(totalCount: totalCount, pageSize: max(1, pageSize))
        let clampedPage = min(max(1, page), totalPages)
        let start = (clampedPage - 1) * max(1, pageSize)
        let end = min(totalCount, start + max(1, pageSize))
        let pagePlaylists = start < end ? Array(playlists[start..<end]) : []

        PagedScrollView(
            page: [page, pageSize],
            showsQuickScrollButtons: true,
            topOverscrollPolicy: .bounded(maxDistance: 52)
        ) {
            VStack(spacing: 0) {
                Color.clear.frame(height: TransparentHeaderStyle.secondary.visualHeight)
                VStack(spacing: 12) {
                    NeiroSkeletonCrossfade(isLoading: store.isRestoringSnapshot) {
                        PlaylistListSkeleton(count: 4, horizontalPadding: 14)
                    } content: {
                        if playlists.isEmpty {
                            EmptyStateView(
                                title: "暂无播放列表",
                                systemImage: "rectangle.stack",
                                message: "点右上角新建列表"
                            )
                            .frame(maxWidth: .infinity, minHeight: 320)
                        } else {
                            VStack(alignment: .leading, spacing: 24) {
                                LazyVStack(spacing: 12) {
                                    ForEach(pagePlaylists) { pl in
                                        NavigationLink {
                                            LocalPersonalPlaylistDetailView(playlistID: pl.id, scope: scope)
                                        } label: {
                                            LocalPersonalPlaylistCardRow(
                                                playlist: pl,
                                                scope: scope,
                                                resolvedSiteCodes: resolvedSiteCodes(for: pl)
                                            )
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                                .padding(.horizontal, 14)

                                NumericPaginationBar(
                                    page: $page,
                                    totalPages: totalPages,
                                    pageSize: $pageSize,
                                    totalCount: totalCount
                                )
                                .padding(.horizontal, 14)
                            }
                        }
                    }
                }
            }
            .miniPlayerContentPadding()
        }
        .transparentHeader(.secondary, NeiroLocalization.string("播放列表"), onBack: { dismiss() }) {
            Button {
                floatingPanel.presentSheet(
                    LocalPersonalPlaylistEditorSheet(scope: scope, existing: nil),
                    detents: [.height(320), .medium]
                )
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(NeiroTheme.textPrimary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("新建播放列表")
        }
        .background(NeiroTheme.background)
        .onChange(of: totalPages) { _, newTotal in
            let clamped = max(1, newTotal)
            if page > clamped { page = clamped }
        }
    }

    private func resolvedSiteCodes(for pl: LocalPersonalPlaylist) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for entry in pl.entries {
            let code: String? = switch entry.kind {
            case .webWork(let k): store.webWorkRecord(for: k)?.twoLetterCode
            case .fileTreeTrack(let k): store.trackRecord(scope: scope, identityKey: k)?.twoLetterCode
            case .catalogWork: nil
            }
            if let code, seen.insert(code).inserted {
                result.append(code)
            }
        }
        return result
    }
}

/// 1:1 复刻主站 `CreatePlaylistView` / `EditPlaylistMetadataView` 的新建与编辑半屏表单。
private struct LocalPersonalPlaylistEditorSheet: View {
    let scope: ExternalLibraryScope
    let existing: LocalPersonalPlaylist?

    @Environment(FloatingPanelCoordinator.self) private var floatingPanel
    @State private var name: String
    @State private var descriptionText: String

    private let store = ExternalPersonalLibraryStore.shared

    init(scope: ExternalLibraryScope, existing: LocalPersonalPlaylist?) {
        self.scope = scope
        self.existing = existing
        _name = State(initialValue: existing?.title ?? "")
        _descriptionText = State(initialValue: existing?.description ?? "")
    }

    var body: some View {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("名称")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(NeiroTheme.textSecondary)
                    TextField("输入播放列表名称", text: $name)
                        .textFieldStyle(.plain)
                        .foregroundStyle(NeiroTheme.textPrimary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(NeiroTheme.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(NeiroTheme.hairline, lineWidth: 0.8)
                        }
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text("描述")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(NeiroTheme.textSecondary)
                    TextField("描述", text: $descriptionText, axis: .vertical)
                        .lineLimit(2...3)
                        .textFieldStyle(.plain)
                        .foregroundStyle(NeiroTheme.textPrimary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .frame(minHeight: 52, alignment: .topLeading)
                        .background(NeiroTheme.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(NeiroTheme.hairline, lineWidth: 0.8)
                        }
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
            .padding(.bottom, 16)
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollIndicators(.hidden)
        .background(NeiroTheme.background)
        .neiroSheetHeader(
            title: NeiroLocalization.string(existing == nil ? "新建播放列表" : "编辑播放列表"),
            leading: { EmptyView() },
            trailing: {
                Button(existing == nil ? "创建" : "保存") {
                    guard !trimmed.isEmpty else { return }
                    if let existing {
                        store.updatePlaylist(id: existing.id, title: trimmed, description: descriptionText, scope: scope)
                    } else {
                        _ = store.createPlaylist(title: trimmed, description: descriptionText, scope: scope)
                    }
                    NeiroHaptics.notification(.success)
                    floatingPanel.dismiss()
                }
                .buttonStyle(NeiroTextActionStyle())
                .disabled(trimmed.isEmpty)
            }
        )
    }
}

struct LocalPersonalPlaylistDetailView: View {
    let playlistID: UUID
    let scope: ExternalLibraryScope

    @Environment(\.dismiss) private var dismiss
    @Environment(\.asmrAPI) private var api
    @Environment(AuthSession.self) private var auth
    @Environment(UserLibraryService.self) private var library
    @Environment(ExternalSourceRegistry.self) private var externalSources
    @Environment(ExternalSourcesSettings.self) private var externalSettings: ExternalSourcesSettings?
    @Environment(FloatingPanelCoordinator.self) private var floatingPanel
    @Environment(\.sourceRequestContext) private var currentRequestContext

    @State private var isManageMode = false
    @State private var contentMode: LibraryContentMode = .works
    @State private var didSelectInitialMode = false
    @State private var page: Int = 1
    @State private var pageSize: Int = 20
    @State private var trackPage: Int = 1
    @State private var trackPageSize: Int = 20
    @State private var showDeleteConfirm = false
    @State private var selectedWebWork: Work?
    @State private var selectedDirectoryJump: ExternalDirectoryJumpTarget?

    private let store = ExternalPersonalLibraryStore.shared
    private var playlist: LocalPersonalPlaylist? { store.playlists(for: scope).first { $0.id == playlistID } }

    var body: some View {
        let split: (webs: [LocalExternalWebWorkRecord], tracks: [LocalFileTreeTrackRecord]) = playlist.map {
            splitEntries(for: $0)
        } ?? ([], [])
        let isMixed = !split.webs.isEmpty && !split.tracks.isEmpty
        let effectiveMode: LibraryContentMode = isMixed ? contentMode : (!split.tracks.isEmpty ? .tracks : .works)
        let currentTotalPages: Int = {
            guard let playlist else { return 1 }
            if isManageMode {
                return Pagination.pageCount(totalCount: playlist.entries.count, pageSize: max(1, pageSize))
            }
            let count = effectiveMode == .tracks ? split.tracks.count : split.webs.count
            return Pagination.pageCount(totalCount: count, pageSize: max(1, effectiveMode == .tracks ? trackPageSize : pageSize))
        }()
        PagedScrollView(
            page: "\(isManageMode ? 1 : 0)|\(effectiveMode.rawValue)|\(page)|\(pageSize)|\(trackPage)|\(trackPageSize)",
            showsQuickScrollButtons: true,
            topOverscrollPolicy: .bounded(maxDistance: 52)
        ) {
            VStack(spacing: 0) {
                Color.clear.frame(height: TransparentHeaderStyle.playlistDetail.slotHeight)
                if let playlist {
                    VStack(spacing: 16) {
                        detailHeader(playlist)
                        detailContents(playlist, webs: split.webs, tracks: split.tracks, effectiveMode: effectiveMode)
                    }
                }
            }
            .miniPlayerContentPadding()
        }
        .transparentHeader(.playlistDetail, playlist?.title ?? NeiroLocalization.string("播放列表"), onBack: { dismiss() }) {
            if isMixed && !isManageMode {
                CatalogContentModeToggleButton(mode: $contentMode)
            }
        }
        .background(NeiroTheme.background)
        .onAppear {
            if !didSelectInitialMode {
                didSelectInitialMode = true
                if split.webs.isEmpty && !split.tracks.isEmpty {
                    contentMode = .tracks
                }
            }
        }
        .onChange(of: currentTotalPages) { _, newTotal in
            let clamped = max(1, newTotal)
            if effectiveMode == .tracks && !isManageMode {
                if trackPage > clamped { trackPage = clamped }
            } else {
                if page > clamped { page = clamped }
            }
        }
        .floatingConfirmation(
            NeiroLocalization.string("删除播放列表？"),
            isPresented: $showDeleteConfirm,
            message: "删除后本机歌单记录不可恢复。",
            confirmTitle: "删除"
        ) {
            if let playlist {
                store.deletePlaylist(id: playlist.id, scope: scope)
            }
            dismiss()
        }
        .navigationDestination(item: $selectedWebWork) { work in
            if let api {
                WorkDetailView(work: work, api: api, externalSources: externalSources)
            }
        }
        .navigationDestination(item: $selectedDirectoryJump) { jump in
            ExternalSourcesView(initialDirectoryJump: jump)
                .environment(\.sourceRequestContext, .external)
        }
    }

    private func detailHeader(_ playlist: LocalPersonalPlaylist) -> some View {
        let codes = resolvedSiteCodes(for: playlist)
        return VStack(alignment: .center, spacing: 12) {
            if let desc = playlist.description, !desc.isEmpty {
                Text(desc)
                    .font(.system(size: 18))
                    .foregroundStyle(NeiroTheme.textSecondary)
                    .multilineTextAlignment(.center)
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 32)
            }

            let detailMeta = PlaylistMetadataText.localLine(
                count: playlist.entries.count,
                siteCodes: codes
            )
            Text(verbatim: detailMeta)
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(NeiroTheme.textSecondary)
                .multilineTextAlignment(.center)
                .lineLimit(1)

            HStack(spacing: 10) {
                Button("编辑") {
                    floatingPanel.presentSheet(
                        LocalPersonalPlaylistEditorSheet(scope: scope, existing: playlist),
                        detents: [.height(320), .medium]
                    )
                }
                .buttonStyle(PlaylistActionStyle(compact: true))

                Button(isManageMode ? "完成" : "管理") {
                    withAnimation(.easeInOut(duration: 0.2)) { isManageMode.toggle() }
                }
                .buttonStyle(PlaylistActionStyle(isActive: isManageMode, compact: true))

                Button("删除") {
                    showDeleteConfirm = true
                }
                .buttonStyle(PlaylistActionStyle(compact: true))
            }
            .frame(maxWidth: 248)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .padding(.horizontal, 20)
        .frame(maxWidth: .infinity, alignment: .center)
    }

    @ViewBuilder
    private func detailContents(
        _ playlist: LocalPersonalPlaylist,
        webs: [LocalExternalWebWorkRecord],
        tracks: [LocalFileTreeTrackRecord],
        effectiveMode: LibraryContentMode
    ) -> some View {
        if playlist.entries.isEmpty {
            EmptyStateView(title: "列表为空", systemImage: "rectangle.stack", message: "可将外源作品或单首曲目加入此处")
                .frame(minHeight: 220)
        } else if isManageMode {
            let sortedEntries = playlist.entries.sorted { $0.addedAt > $1.addedAt }
            let slice = LibrarySingleKindSlice.slice(sortedEntries, page: page, pageSize: pageSize)
            VStack(spacing: 12) {
                VStack(spacing: 8) {
                    ForEach(slice.items) { entry in
                        manageEntryRow(entry, playlistID: playlist.id)
                    }
                }
                .padding(.horizontal, 14)

                NumericPaginationBar(
                    page: $page,
                    totalPages: slice.totalPages,
                    pageSize: $pageSize,
                    totalCount: slice.totalCount
                )
                .padding(.horizontal, 14)
            }
            .id("local-pl-manage-\(page)-\(pageSize)")
        } else if effectiveMode == .tracks {
            let slice = LibrarySingleKindSlice.slice(tracks, page: trackPage, pageSize: trackPageSize)
            VStack(alignment: .leading, spacing: 16) {
                FileTreeTracksLibrarySection(
                    scope: scope,
                    tracks: slice.items,
                    showsSiteCode: scope == .external,
                    showsProgressBadge: true,
                    onOpenDirectory: { track in
                        switch scope {
                        case .external:
                            ExternalDirectoryJumpTarget.navigate(for: track, settings: externalSettings ?? .shared) {
                                selectedDirectoryJump = $0
                            }
                        case .selfHosted:
                            SelfHostedDirectoryJumpTarget.navigate(for: track, scope: scope)
                        }
                    },
                    onRemoveTrack: { track in
                        let entryKey = LocalPersonalPlaylistEntry(
                            kind: .fileTreeTrack(identityKey: track.trackIdentityKey),
                            addedAt: Date()
                        ).stableKey
                        store.removeEntry(stableKey: entryKey, fromPlaylist: playlist.id, scope: scope)
                    },
                    onOpenTrack: { track in
                        openPlaylistTrack(track, playlistID: playlist.id)
                    }
                )

                NumericPaginationBar(
                    page: $trackPage,
                    totalPages: slice.totalPages,
                    pageSize: $trackPageSize,
                    totalCount: slice.totalCount
                )
                .padding(.horizontal, 14)
            }
            .id("local-pl-tracks-\(trackPage)-\(trackPageSize)")
        } else {
            let slice = LibrarySingleKindSlice.slice(webs, page: page, pageSize: pageSize)
            let webWorks = slice.items.map { $0.toWork() }
            let coverURLs: [Int: URL] = Dictionary(
                uniqueKeysWithValues: webWorks.compactMap { w in
                    w.sourceMount?.coverURL.map { (w.id, $0) }
                }
            )
            VStack(alignment: .leading, spacing: 16) {
                MasonryWorkGrid(
                    works: webWorks,
                    coverURLs: coverURLs,
                    onTapWork: { selectedWebWork = $0 },
                    onContextAction: { work, action in
                        WorkContextActionRouter(
                            auth: auth, library: library, floatingPanel: floatingPanel, onLogin: {}
                        ).handle(work, action)
                    },
                    favouriteLabel: { work in
                        let router = WorkContextActionRouter(
                            auth: auth, library: library, floatingPanel: floatingPanel, onLogin: {}
                        )
                        return (router.favouriteTitle(for: work), router.favouriteImage(for: work), false)
                    },
                    onRemoveFromPlaylist: { work in
                        guard let mount = work.sourceMount else { return }
                        let entryKey = LocalPersonalPlaylistEntry(
                            kind: .webWork(identityKey: mount.identityKey),
                            addedAt: Date()
                        ).stableKey
                        store.removeEntry(stableKey: entryKey, fromPlaylist: playlist.id, scope: scope)
                    },
                    appliesBlocklist: false,
                    showsBlockedNotice: false,
                    hidesLegacyUpdatedDate: true,
                    hidesSourceBadgeInCard: true,
                    cornerSourceCodeForWork: { work in
                        work.sourceMount.map {
                            ExternalSourceID.twoLetterCode(providerID: $0.providerID, instanceID: $0.instanceID)
                        }
                    }
                )
                .padding(.horizontal, 14)

                NumericPaginationBar(
                    page: $page,
                    totalPages: slice.totalPages,
                    pageSize: $pageSize,
                    totalCount: slice.totalCount
                )
                .padding(.horizontal, 14)
            }
            .id("local-pl-webs-\(page)-\(pageSize)")
        }
    }

    private func openPlaylistTrack(_ track: LocalFileTreeTrackRecord, playlistID: UUID) {
        if track.isSourceRemoved {
            ExternalRemovedRecordConfirmation.present(
                title: track.trackTitle,
                isWebWork: false,
                floatingPanel: floatingPanel
            ) {
                store.removeFileTreeTrack(scope: scope, trackIdentityKey: track.trackIdentityKey)
            }
        } else if scope == .external {
            if !ExternalLibraryPlaybackHelper.playExternalTrack(track, registry: externalSources) {
                ExternalDirectoryJumpTarget.navigate(for: track, settings: externalSettings ?? .shared) {
                    selectedDirectoryJump = $0
                }
            }
        } else {
            _ = ExternalLibraryPlaybackHelper.playSelfHostedTrack(track, api: api)
        }
    }

    private func manageEntryRow(_ entry: LocalPersonalPlaylistEntry, playlistID: UUID) -> some View {
        HStack(spacing: 12) {
            manageThumbAndTitle(entry)
            Spacer(minLength: 4)
            Button {
                store.removeEntry(stableKey: entry.stableKey, fromPlaylist: playlistID, scope: scope)
            } label: {
                Image(systemName: "minus.circle.fill")
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, NeiroTheme.destructiveAccent)
                    .font(.system(size: 19))
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("从列表移除")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private func manageThumbAndTitle(_ entry: LocalPersonalPlaylistEntry) -> some View {
        switch entry.kind {
        case .webWork(let key):
            if let web = store.webWorkRecord(for: key) {
                RemoteImage(
                    url: web.coverURLString.flatMap(URL.init(string:)),
                    contentMode: .fill,
                    targetPointSize: CGSize(width: 88, height: 88),
                    fallbackImage: ExternalFallbackArtwork.cardFallbackImage(for: web.toWork(), isSourceRemoved: web.isSourceRemoved)
                )
                .environment(\.sourceRequestContext, .external)
                .frame(width: 44, height: 44)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(web.title)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(NeiroTheme.textPrimary)
                        .lineLimit(2)
                    Text(verbatim: [web.catalogRJ, web.twoLetterCode].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption2)
                        .foregroundStyle(NeiroTheme.textTertiary)
                        .lineLimit(1)
                }
            }
        case .fileTreeTrack(let key):
            if let track = store.trackRecord(scope: scope, identityKey: key) {
                Group {
                    if let url = track.artworkURLString.flatMap(URL.init(string:)), !track.isSourceRemoved {
                        RemoteImage(
                            url: url,
                            contentMode: .fill,
                            targetPointSize: CGSize(width: 88, height: 88),
                            fallbackImage: ExternalFallbackArtwork.trackRowFallbackImage(for: track)
                        )
                        .environment(\.sourceRequestContext, scope == .external ? .external : currentRequestContext)
                    } else if let img = ExternalFallbackArtwork.trackRowFallbackImage(for: track) {
                        Image(uiImage: img)
                            .resizable()
                            .scaledToFill()
                    } else {
                        Color(.secondarySystemBackground)
                    }
                }
                .frame(width: 44, height: 44)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(track.trackTitle)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(NeiroTheme.textPrimary)
                        .lineLimit(2)
                    Text(verbatim: track.isSourceRemoved ? NeiroLocalization.string("已移除") : "\(track.twoLetterCode) · \(track.formattedMetaLine)")
                        .font(.caption2)
                        .foregroundStyle(track.isSourceRemoved ? NeiroTheme.accentText : NeiroTheme.textTertiary)
                        .lineLimit(1)
                }
            }
        case .catalogWork(_, let sid, let title):
            Text(title ?? sid ?? "")
                .font(.body.weight(.semibold))
                .foregroundStyle(NeiroTheme.textPrimary)
        }
    }

    private func splitEntries(for pl: LocalPersonalPlaylist) -> (webs: [LocalExternalWebWorkRecord], tracks: [LocalFileTreeTrackRecord]) {
        let sorted = pl.entries.sorted { $0.addedAt > $1.addedAt }
        var webs: [LocalExternalWebWorkRecord] = []
        var tracks: [LocalFileTreeTrackRecord] = []
        for entry in sorted {
            switch entry.kind {
            case .webWork(let key):
                if let rec = store.webWorkRecord(for: key) {
                    webs.append(rec)
                }
            case .fileTreeTrack(let key):
                if let tr = store.trackRecord(scope: scope, identityKey: key) {
                    tracks.append(tr)
                }
            case .catalogWork:
                break
            }
        }
        return (webs, tracks)
    }

    private func resolvedSiteCodes(for pl: LocalPersonalPlaylist) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for entry in pl.entries {
            let code: String? = switch entry.kind {
            case .webWork(let k): store.webWorkRecord(for: k)?.twoLetterCode
            case .fileTreeTrack(let k): store.trackRecord(scope: scope, identityKey: k)?.twoLetterCode
            case .catalogWork: nil
            }
            if let code, seen.insert(code).inserted {
                result.append(code)
            }
        }
        return result
    }
}

struct LocalPersonalPlaylistCardRow: View {
    let playlist: LocalPersonalPlaylist
    let scope: ExternalLibraryScope
    let resolvedSiteCodes: [String]
    @ScaledMetric(relativeTo: .subheadline) private var playlistTitleSize: CGFloat = 20

    var body: some View {
        let metaLine = PlaylistMetadataText.localLine(
            count: playlist.entries.count,
            siteCodes: resolvedSiteCodes
        )
        HStack(alignment: .center, spacing: 10) {
            HStack(alignment: .center, spacing: 16) {
                LocalPlaylistThumbView(playlist: playlist, scope: scope, size: 70, cornerRadius: 10)

                PlaylistRowTextLayout {
                    Text(playlist.title)
                        .font(.system(size: playlistTitleSize, weight: .semibold))
                        .foregroundStyle(NeiroTheme.textPrimary)
                        .lineLimit(1)
                        .fixedSize(horizontal: false, vertical: true)
                } metadata: {
                    Text(verbatim: metaLine)
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(NeiroTheme.textSecondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .layoutPriority(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Image(systemName: "chevron.right")
                .font(.system(size: 12))
                .foregroundStyle(NeiroTheme.textTertiary)
                .accessibilityHidden(true)
        }
        .padding(14)
        .neiroCardSurface(cornerRadius: 15)
        .contentShape(Rectangle())
    }
}

// MARK: - 个人库播放统一入口（外源与自建目录单曲均直接起播并续接断点）

enum ExternalLibraryPlaybackHelper {
    /// 直接播放自建文件树中已记录的单首音视频，保留服务端封面地址并恢复上次中断位置。
    @MainActor
    @discardableResult
    static func playSelfHostedTrack(_ track: LocalFileTreeTrackRecord, api: AsmrAPI?) -> Bool {
        guard let api else { return false }
        let ext = track.fileExt.lowercased()
        let isVideo = ["mp4", "mov", "m4v", "mkv", "webm", "avi", "flv"].contains(ext)
        let hash = track.selfHostedTrackHash ?? track.rawTrackKey
        guard let node = try? TrackNode(
            type: isVideo ? .video : .audio,
            title: track.trackTitle,
            hash: hash,
            mediaStreamUrl: track.mediaStreamUrl,
            size: track.fileSize,
            duration: track.durationSeconds,
            formatHint: ext.isEmpty ? nil : ext
        ) else {
            return false
        }
        let selfHostedServerID: UUID? = if track.scopeKey.hasPrefix("selfhosted_"),
                                           let scopedID = UUID(uuidString: String(track.scopeKey.dropFirst("selfhosted_".count))) {
            scopedID
        } else {
            SelfHostedServerStore.shared.routeOverride(forURL: api.client.effectiveBaseURL)?.serverID
                ?? SelfHostedServerStore.shared.activeServer?.id
        }
        let folderName = track.directoryPath.split(separator: "/").last.map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let audioTrack = AudioTrack(
            from: node,
            workId: track.selfHostedWorkID,
            baseURL: api.client.effectiveBaseURL,
            artworkUrl: track.artworkURLString,
            sourceId: nil,
            workTitle: folderName,
            circleName: folderName,
            voiceActors: nil,
            mediaRoute: api.client.preferredMediaRoute,
            allowsPlayableVideo: isVideo,
            isFromDirectoryTree: true,
            selfHostedDirectoryKey: track.rawWorkKey,
            selfHostedServerID: selfHostedServerID
        ) else {
            return false
        }
        NeiroVideoPlaybackCoordinator.shared.stopAllPiP()
        AudioPlayerService.shared.playQueue([audioTrack], from: 0, seekTo: track.validResumePosition)
        let capturedGeneration = AudioPlayerService.shared.currentPlaybackGeneration
        Task { @MainActor in
            await hydrateSelfHostedDirectoryQueue(
                startingTrack: audioTrack,
                directoryKey: track.rawWorkKey,
                directoryPath: track.directoryPath,
                api: api,
                expectedGeneration: capturedGeneration
            )
        }
        return true
    }

    /// 直接播放外源目录单首音轨，使用 `SourceTrackRef` 在线动态解析流地址并恢复上次断点。
    @MainActor
    @discardableResult
    static func playExternalTrack(_ track: LocalFileTreeTrackRecord, registry: ExternalSourceRegistry?) -> Bool {
        guard let registry else { return false }
        let combinedID = "\(track.providerID)|\(track.instanceID)"
        guard let provider = registry.provider(forProviderID: combinedID)
            ?? registry.provider(forProviderID: track.providerID) else {
            return false
        }
        let ext = track.fileExt.lowercased()
        let isVideo = ["mp4", "mov", "m4v", "mkv", "webm", "avi", "flv"].contains(ext)
        guard let node = try? TrackNode(
            type: isVideo ? .video : .audio,
            title: track.trackTitle,
            hash: track.rawTrackKey,
            mediaStreamUrl: provider.descriptor.capabilities.requiresPerPlaybackMediaResolution ? nil : track.mediaStreamUrl,
            size: track.fileSize,
            duration: track.durationSeconds,
            sourceTrackMount: SourceTrackMount(rawTrackKey: track.rawTrackKey),
            formatHint: ext.isEmpty ? nil : ext
        ) else {
            return false
        }
        let rj = ExternalRJPattern.firstMatch(in: track.trackTitle) ?? ExternalRJPattern.firstMatch(in: track.rawWorkKey)
        let coverURL = track.artworkURLString.flatMap(URL.init(string:))
            ?? rj.flatMap { ExternalDLsiteArtwork.coverURL(catalogRJ: $0) }
        let mount = SourceMountIdentity(
            providerID: track.providerID,
            instanceID: track.instanceID,
            rawWorkKey: track.rawWorkKey,
            catalogRJ: rj,
            sourcePageURL: nil,
            coverURL: coverURL,
            displayTitle: track.directoryPath.isEmpty ? track.trackTitle : track.directoryPath,
            sourceBadge: provider.descriptor.badgeName
        )
        guard let stubWork = try? Work(
            id: LocalExternalWebWorkRecord.virtualWorkID(for: mount.identityKey),
            title: track.directoryPath.isEmpty ? track.trackTitle : track.directoryPath,
            sourceId: rj,
            sourceUrl: nil,
            circleName: nil,
            progress: nil,
            sourceMount: mount
        ) else {
            return false
        }
        let ref = SourceTrackRef(
            work: SourceWorkRef(descriptor: provider.descriptor, rawWorkKey: track.rawWorkKey),
            rawTrackKey: track.rawTrackKey
        )
        guard let audioTrack = AudioTrack.external(
            from: node,
            work: stubWork,
            mount: mount,
            capabilities: provider.descriptor.capabilities,
            workTitle: track.directoryPath.isEmpty ? nil : track.directoryPath,
            sourceTrackRef: ref,
            allowsPlayableVideo: isVideo,
            isFromDirectoryTree: true
        ) else {
            return false
        }
        NeiroVideoPlaybackCoordinator.shared.stopAllPiP()
        AudioPlayerService.shared.playQueue([audioTrack], from: 0, seekTo: track.validResumePosition)
        let capturedGeneration = AudioPlayerService.shared.currentPlaybackGeneration
        Task { @MainActor in
            await hydrateExternalDirectoryQueue(
                startingTrack: audioTrack,
                stubWork: stubWork,
                mount: mount,
                provider: provider,
                expectedGeneration: capturedGeneration
            )
        }
        return true
    }

    /// 供「播放队列」在仅有单轨（如继续收听起播或待命快照恢复）时按所属目录补全同级音轨。
    @MainActor
    static func hydrateDirectoryQueueIfNeeded(
        for track: AudioTrack,
        api: AsmrAPI?,
        registry: ExternalSourceRegistry?
    ) async {
        let player = AudioPlayerService.shared
        guard player.queue.count <= 1, player.currentTrack?.id == track.id else { return }
        let capturedGeneration = player.currentPlaybackGeneration
        if track.mediaRoute.isExternal,
           let mount = track.sourceMount,
           ExternalSourceID.isDirectoryProvider(providerID: mount.providerID),
           let registry,
           let provider = registry.provider(for: mount),
           let stubWork = player.cachedWork(for: track.workId ?? LocalExternalWebWorkRecord.virtualWorkID(for: mount.identityKey))
            ?? (try? Work(
                id: track.workId ?? LocalExternalWebWorkRecord.virtualWorkID(for: mount.identityKey),
                title: track.album ?? mount.displayTitle ?? track.title,
                sourceId: mount.catalogRJ,
                sourceUrl: mount.sourcePageURL?.absoluteString,
                circleName: track.artist,
                sourceMount: mount
            )) {
            await hydrateExternalDirectoryQueue(
                startingTrack: track,
                stubWork: stubWork,
                mount: mount,
                provider: provider,
                expectedGeneration: capturedGeneration
            )
        } else if track.mediaRoute.isSelfHosted,
                  track.isFromDirectoryTree,
                  !track.canOpenWorkDetail,
                  let api {
            await hydrateSelfHostedDirectoryQueue(
                startingTrack: track,
                directoryKey: track.selfHostedDirectoryKey,
                directoryPath: track.album ?? "",
                api: api,
                expectedGeneration: capturedGeneration
            )
        }
    }

    @MainActor
    private static func hydrateExternalDirectoryQueue(
        startingTrack: AudioTrack,
        stubWork: Work,
        mount: SourceMountIdentity,
        provider: any ExternalSourceProvider,
        expectedGeneration: Int
    ) async {
        let ref = SourceWorkRef(descriptor: provider.descriptor, rawWorkKey: mount.rawWorkKey)
        guard let nodes = try? await provider.fetchTracks(ref: ref), !Task.isCancelled else { return }
        let isVideoAudio = startingTrack.isVideoAudioTrack
        let audioNodes = isVideoAudio ? nodes.filter(\.isNativelyPlayableVideoFile) : nodes.filter(\.isAudio)
        let builtTracks: [AudioTrack] = audioNodes.compactMap { node in
            guard let trackKey = node.sourceTrackMount?.rawTrackKey, !trackKey.isEmpty else { return nil }
            let trackRef = SourceTrackRef(work: ref, rawTrackKey: trackKey)
            return AudioTrack.external(
                from: node,
                work: stubWork,
                mount: mount,
                capabilities: provider.descriptor.capabilities,
                workTitle: stubWork.title.isEmpty ? nil : stubWork.title,
                sourceTrackRef: trackRef,
                allowsPlayableVideo: isVideoAudio,
                isFromDirectoryTree: true
            )
        }
        guard !builtTracks.isEmpty else { return }
        let targetHash = startingTrack.sourceTrackRef?.rawTrackKey ?? startingTrack.hash
        guard let matchIndex = builtTracks.firstIndex(where: {
            ($0.sourceTrackRef?.rawTrackKey ?? $0.hash) == targetHash
                || (startingTrack.hash != nil && $0.hash == startingTrack.hash)
        }) else {
            return
        }
        AudioPlayerService.shared.applyHydratedDirectoryQueue(
            builtTracks,
            currentIndex: matchIndex,
            expectedTrackID: startingTrack.id,
            expectedGeneration: expectedGeneration
        )
    }

    @MainActor
    private static func hydrateSelfHostedDirectoryQueue(
        startingTrack: AudioTrack,
        directoryKey: String?,
        directoryPath: String,
        api: AsmrAPI,
        expectedGeneration: Int
    ) async {
        let trimmedKey = (directoryKey ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let apiDirPath = (trimmedKey.isEmpty || trimmedKey == "root") ? "" : trimmedKey
        let folderName = directoryPath.split(separator: "/").last.map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
        let matchedOverride: SelfHostedRouteOverride? = {
            if let serverID = startingTrack.selfHostedServerID {
                return SelfHostedServerStore.shared.routeOverride(forServerID: serverID)
            }
            return startingTrack.streamUrl.flatMap(URL.init(string:)).flatMap {
                SelfHostedServerStore.shared.routeOverride(forURL: $0)
            }
        }()
        if startingTrack.selfHostedServerID != nil && matchedOverride == nil {
            return
        }
        let effectiveOriginRoute: APIOriginRoute? = matchedOverride.map { .selfHosted($0) }
        let baseURL = matchedOverride?.baseURL ?? api.client.effectiveBaseURL
        let route: AudioMediaRoute = matchedOverride.map { .selfHosted(headers: $0.additionalHeaders) } ?? api.client.preferredMediaRoute
        let resolvedKey = apiDirPath.isEmpty ? "root" : apiDirPath
        let isVideoAudio = startingTrack.isVideoAudioTrack

        var allEntries: [SelfHostedDirectoryEntry] = []
        var page = 1
        let pageSize = 200
        while page <= 20 {
            guard let resp = try? await api.getSelfHostedDirectories(
                path: apiDirPath,
                page: page,
                pageSize: pageSize,
                originRoute: effectiveOriginRoute
            ), !Task.isCancelled else {
                break
            }
            allEntries.append(contentsOf: resp.items)
            if resp.items.count < pageSize || allEntries.count >= resp.pagination.totalCount {
                break
            }
            page += 1
        }
        let selfHostedServerID = startingTrack.selfHostedServerID
            ?? matchedOverride?.serverID
            ?? SelfHostedServerStore.shared.routeOverride(forURL: baseURL)?.serverID
            ?? SelfHostedServerStore.shared.activeServer?.id
        let tracks = allEntries
            .filter {
                guard let node = $0.asTrackNode() else { return false }
                return isVideoAudio ? node.isNativelyPlayableVideoFile : node.isAudio
            }
            .compactMap { entry in
                entry.toAudioTrack(
                    baseURL: baseURL,
                    mediaRoute: route,
                    directoryFolderName: folderName,
                    directoryKey: resolvedKey,
                    allowsPlayableVideo: isVideoAudio,
                    selfHostedServerID: selfHostedServerID
                )
            }
        guard !tracks.isEmpty else { return }
        let matchIndex: Int? = tracks.firstIndex(where: { candidate in
            if let hash = startingTrack.hash, !hash.isEmpty {
                return candidate.hash == hash
            }
            if let url = startingTrack.streamUrl, !url.isEmpty, candidate.streamUrl == url {
                return true
            }
            return startingTrack.streamUrl == nil && candidate.title == startingTrack.title
        })
        guard let matchIndex else {
            return
        }
        AudioPlayerService.shared.applyHydratedDirectoryQueue(
            tracks,
            currentIndex: matchIndex,
            expectedTrackID: startingTrack.id,
            expectedGeneration: expectedGeneration
        )
    }
}

// MARK: - 外源收听统计（1:1 复刻主站汇总卡片、开放昼夜作息与年度热力图、支持单/多轨时间线；紧凑来源分布替代癖好雷达）

struct ExternalListeningStatisticsView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.asmrAPI) private var api
    @Environment(ExternalSourceRegistry.self) private var externalSources

    @State private var granularity: SummaryGranularity = .day
    @State private var selectedYear: Int = Calendar.current.component(.year, from: Date())
    @State private var selectedDay: Date? = Calendar.current.startOfDay(for: Date())
    @State private var selectedRhythmHour: Int?
    @State private var selectedWork: Work?
    @State private var pendingDeleteSessionIDs: [String]?
    @State private var showClearAllConfirm = false

    private let store = ExternalPersonalLibraryStore.shared

    private var daysBack: Int {
        switch granularity {
        case .day: return 1
        case .week: return 7
        case .month: return 30
        case .year: return 365
        }
    }

    var body: some View {
        let stats = store.externalStatsSlice(daysBack: daysBack)
        let isStatsLoading = store.isRestoringSnapshot
        let summarySnap = makeSummarySnapshot(stats: stats)
        let summaryPhase: ListeningSummaryCards.Phase = isStatsLoading
            ? .loading
            : ((stats.seconds > 0 || stats.trackPlays > 0) ? .content : .empty)

        ScrollView {
            VStack(spacing: 0) {
                Color.clear.frame(height: TransparentHeaderStyle.secondary.visualHeight + 8)

                VStack(spacing: 30) {
                    ListeningSummaryCards(
                        snapshot: summarySnap,
                        phase: summaryPhase,
                        granularity: $granularity
                    )
                    .environment(\.sourceRequestContext, .external)
                    .padding(.horizontal, 20)

                    NeiroSkeletonCrossfade(isLoading: isStatsLoading) {
                        ExternalStatsDigestSkeleton()
                    } content: {
                        VStack(spacing: 30) {
                            if !stats.bySite.isEmpty {
                                sourceDistributionSection(total: stats.seconds, items: stats.bySite)
                                    .padding(.horizontal, 20)
                            }

                            rhythmSection(hourly: stats.hourly)
                                .padding(.horizontal, 20)
                        }
                    }

                    heatmapAndTimelineSection
                }
            }
            .miniPlayerContentPadding()
        }
        .scrollIndicators(.hidden)
        .transparentHeader(.secondary, NeiroLocalization.string("收听统计"), onBack: { dismiss() }) {
            Button {
                showClearAllConfirm = true
            } label: {
                Image(systemName: "eraser")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(colorScheme == .dark ? .white : NeiroTheme.textPrimary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("清空本机数据")
        }
        .background(NeiroTheme.background)
        .floatingConfirmation(
            NeiroLocalization.string("清空本机数据？"),
            isPresented: $showClearAllConfirm,
            message: "将删除外源本机收听记录、统计与续播断点，收藏、进度与歌单仍会保留。",
            confirmTitle: "清空"
        ) {
            store.clearAllExternalListeningData()
            AudioPlayerService.shared.resetExternalListeningTracking()
            selectedRhythmHour = nil
        }
        .floatingConfirmation(
            NeiroLocalization.string("删除收听记录？"),
            isPresented: Binding(
                get: { pendingDeleteSessionIDs != nil },
                set: { if !$0 { pendingDeleteSessionIDs = nil } }
            ),
            message: String(
                format: NeiroLocalization.string("将删除选中的 %lld 段收听记录，不可恢复。"),
                pendingDeleteSessionIDs?.count ?? 0
            ),
            confirmTitle: NeiroLocalization.string("删除")
        ) {
            if let ids = pendingDeleteSessionIDs {
                let day = selectedDay ?? Calendar.current.startOfDay(for: Date())
                let dayKey = ExternalPersonalLibraryStore.dayKey(for: day)
                store.deleteExternalSessions(ids: ids, dayKey: dayKey)
            }
            pendingDeleteSessionIDs = nil
        }
        .navigationDestination(item: $selectedWork) { work in
            if let api {
                WorkDetailView(work: work, api: api, externalSources: externalSources)
            }
        }
    }

    private func makeSummarySnapshot(
        stats: (seconds: Double, itemCount: Int, trackPlays: Int, activeDays: Int, bySite: [(code: String, seconds: Double)], hourly: [Int: Double])
    ) -> ListeningSummarySnapshot {
        let featuredSession = store.featuredExternalSession(daysBack: daysBack)
        let featuredCode: String? = {
            if let s = featuredSession {
                if let rj = s.catalogRJ, !rj.isEmpty {
                    return "\(rj) · \(s.twoLetterCode)"
                }
                return s.twoLetterCode
            }
            return stats.bySite.first?.code
        }()
        let featuredCover: URL? = featuredSession?.coverURLString.flatMap(URL.init(string:))
            ?? (stats.seconds > 0 ? store.continueListeningWebWorks(limit: 1).first?.coverURLString.flatMap(URL.init(string:)) : nil)

        return ListeningSummarySnapshot(
            durationSeconds: stats.seconds,
            workCount: stats.itemCount,
            trackCount: stats.trackPlays,
            activeDayCount: stats.activeDays,
            coverURL: featuredCover,
            featuredWorkID: featuredSession?.workID,
            featuredTitle: featuredSession?.workTitle,
            featuredCircle: featuredSession?.circleName,
            featuredSourceID: featuredCode,
            fallbackSiteCode: featuredSession?.twoLetterCode ?? stats.bySite.first?.code
        )
    }

    private func sourceDistributionSection(total: Double, items: [(code: String, seconds: Double)]) -> some View {
        // 复用现有 NeiroTheme 语义色谱；首项文本同步使用 accentText 以匹配深浅外观可读性。
        let barColors: [Color] = [NeiroTheme.accentCrimson, NeiroTheme.infoText, NeiroTheme.warningText, NeiroTheme.successText, NeiroTheme.logDebugText]
        let labelColors: [Color] = [NeiroTheme.accentText, NeiroTheme.infoText, NeiroTheme.warningText, NeiroTheme.successText, NeiroTheme.logDebugText]
        let safeTotal = max(1, total)
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("来源分布")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textPrimary)
                Spacer(minLength: 6)
                Text(String(format: NeiroLocalization.string("%lld 站"), items.count))
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(NeiroTheme.accentText)
            }
            GeometryReader { geo in
                let gap: CGFloat = 2.5
                let usableWidth = max(0, geo.size.width - gap * CGFloat(max(0, items.count - 1)))
                let rawWidths = items.map { max(4.0, usableWidth * CGFloat($0.seconds / safeTotal)) }
                let rawSum = rawWidths.reduce(0, +)
                let scale = rawSum > usableWidth && rawSum > 0 ? usableWidth / rawSum : 1.0
                HStack(spacing: gap) {
                    ForEach(Array(items.enumerated()), id: \.offset) { idx, _ in
                        RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                            .fill(barColors[idx % barColors.count])
                            .frame(width: max(0, rawWidths[idx] * scale), height: 6)
                    }
                }
            }
            .frame(height: 6)

            HStack(spacing: 12) {
                ForEach(Array(items.prefix(5).enumerated()), id: \.offset) { idx, entry in
                    let pct = Int(((entry.seconds / safeTotal) * 100).rounded())
                    HStack(spacing: 5) {
                        RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                            .fill(barColors[idx % barColors.count])
                            .frame(width: 6, height: 6)
                        Text("\(entry.code) \(pct)%")
                            .font(.system(size: 11, weight: idx == 0 ? .semibold : .regular).monospacedDigit())
                            .foregroundStyle(idx == 0 ? labelColors[0] : NeiroTheme.textSecondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
        }
    }

    private func rhythmSection(hourly: [Int: Double]) -> some View {
        let hourSeconds = (0..<24).map { hourly[$0] ?? 0 }
        let fallbackPeak = hourSeconds.enumerated().max(by: { $0.element < $1.element })?.offset ?? 2
        let activeHour = selectedRhythmHour ?? fallbackPeak
        let activeSeconds = hourSeconds[activeHour]
        let activePeriod = ListeningRhythmPeriod.period(for: activeHour)
        let maxHourSeconds = hourSeconds.max() ?? 0
        let report = LateNightReport(
            hourSeconds: hourSeconds,
            lateNightShare: 0,
            peakHour: fallbackPeak,
            topLoopedTrack: nil,
            topLateNightVa: nil,
            topLateNightCircle: nil,
            topLateNightTags: [],
            lateNightWorkCount: 0,
            lateNightSessionCount: 0,
            weekdayLateNightSeconds: 0,
            weekdayLateNightPeakHour: nil,
            weekendLateNightSeconds: 0,
            weekendLateNightPeakHour: nil
        )
        let shares = report.periodShares()

        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("昼夜作息")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textPrimary)
                Spacer(minLength: 6)
                Text(String(format: "%02d:00 · %@", activeHour, ListeningSummaryCards.localizedCompactDuration(activeSeconds)))
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(rhythmAccentTextColor(for: activePeriod))
            }

            VStack(spacing: 6) {
                HStack(alignment: .bottom, spacing: 3) {
                    ForEach(TasteProfileScore.circadianDisplayHours, id: \.self) { hour in
                        let seconds = hourSeconds[hour]
                        let ratio = maxHourSeconds > 0 ? max(0.07, seconds / maxHourSeconds) : 0.07
                        let period = ListeningRhythmPeriod.period(for: hour)
                        let isSelected = hour == activeHour
                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                            .fill(rhythmBarColor(for: period))
                            .frame(maxWidth: .infinity)
                            .frame(height: 58 * ratio)
                            .overlay(
                                RoundedRectangle(cornerRadius: 2, style: .continuous)
                                    .strokeBorder(isSelected ? NeiroTheme.textPrimary : .clear, lineWidth: 1.5)
                            )
                            .frame(height: 58, alignment: .bottom)
                            .contentShape(Rectangle())
                            .onTapGesture { selectedRhythmHour = hour }
                    }
                }
                .frame(height: 58)

                HStack {
                    ForEach(TasteProfileScore.circadianTickHours, id: \.self) { tick in
                        Text(String(format: "%02d:00", tick))
                            .font(.system(size: 10, weight: .regular, design: .monospaced))
                            .foregroundStyle(NeiroTheme.textTertiary)
                        if tick != TasteProfileScore.circadianTickHours.last {
                            Spacer(minLength: 2)
                        }
                    }
                }
            }

            VStack(spacing: 8) {
                GeometryReader { geo in
                    let nonZero = shares.filter { $0.percent > 0 }
                    if nonZero.isEmpty || geo.size.width <= 0 {
                        RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                            .fill(NeiroTheme.controlFill)
                    } else {
                        let gap: CGFloat = 2.5
                        let usableWidth = max(0, geo.size.width - gap * CGFloat(max(0, nonZero.count - 1)))
                        let rawWidths = nonZero.map { max(3.0, usableWidth * (Double($0.percent) / 100.0)) }
                        let rawSum = rawWidths.reduce(0, +)
                        let scale = rawSum > usableWidth && rawSum > 0 ? usableWidth / rawSum : 1.0
                        HStack(spacing: gap) {
                            ForEach(Array(nonZero.enumerated()), id: \.element.period) { idx, item in
                                RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                                    .fill(rhythmSegmentColor(for: item.period))
                                    .frame(width: max(0, rawWidths[idx] * scale), height: 5)
                            }
                        }
                    }
                }
                .frame(height: 5)

                let legendCols = Array(
                    repeating: GridItem(.flexible(), spacing: 6, alignment: .leading),
                    count: dynamicTypeSize >= .xLarge ? 2 : 4
                )
                LazyVGrid(columns: legendCols, spacing: 6) {
                    ForEach(shares, id: \.period) { item in
                        HStack(spacing: 5) {
                            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                                .fill(rhythmSegmentColor(for: item.period))
                                .frame(width: 6, height: 6)
                            Text("\(NeiroLocalization.string(item.period.titleKey)) \(item.percent)%")
                                .font(.system(size: 10.5, weight: item.period == .lateNight ? .semibold : .regular).monospacedDigit())
                                .foregroundStyle(item.period == .lateNight ? NeiroTheme.accentText : NeiroTheme.textTertiary)
                                .lineLimit(1)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var heatmapAndTimelineSection: some View {
        let cal = Calendar.current
        let secondsMap = heatmapSecondsByDay(calendar: cal)
        let years = availableYears(calendar: cal)
        let activeDay = selectedDay ?? cal.startOfDay(for: Date())
        let activeDayKey = ExternalPersonalLibraryStore.dayKey(for: activeDay, calendar: cal)
        let daySessions = timelineSessions(forDayKey: activeDayKey)

        VStack(alignment: .leading, spacing: 30) {
            NeiroSkeletonCrossfade(isLoading: store.isRestoringSnapshot) {
                StatsCardSkeleton(showHeatmapGrid: true)
                    .padding(.horizontal, 20)
            } content: {
                AnnualListeningHeatmap(
                    year: selectedYear,
                    secondsByDay: secondsMap,
                    calendar: cal,
                    referenceDate: Date(),
                    reloadToken: store.externalDailyStats.count ^ Int(store.totalExternalListeningSeconds),
                    availableYears: years,
                    onSelectYear: { selectedYear = $0 },
                    selectedDay: $selectedDay
                )
                .padding(.horizontal, 20)
            }

            VStack(alignment: .leading, spacing: 18) {
                Text(formattedDayHeader(activeDay, calendar: cal))
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textPrimary)
                    .padding(.horizontal, 20)

                NeiroSkeletonCrossfade(isLoading: store.isRestoringSnapshot) {
                    ListeningTimelineSkeleton(count: 3, horizontalPadding: 20)
                } content: {
                    if daySessions.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "music.note")
                                .font(.system(size: 28))
                                .foregroundStyle(NeiroTheme.textTertiary)
                            Text("这一天没有收听记录")
                                .font(.caption)
                                .foregroundStyle(NeiroTheme.textTertiary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 24)
                    } else {
                        ListeningTimeline(
                            sessions: daySessions,
                            calendar: cal,
                            onTap: { session in
                                if let rec = store.externalProjectedSessions(forDayKey: activeDayKey).first(where: { $0.id == session.id }) {
                                    openTimelineSession(rec)
                                }
                            },
                            onDelete: { ids in
                                pendingDeleteSessionIDs = ids
                            }
                        )
                        .environment(\.sourceRequestContext, .external)
                        .padding(.horizontal, 20)
                    }
                }
            }
        }
    }

    private func openTimelineSession(_ rec: ExternalListeningSessionRecord) {
        if ExternalSourceID.isDirectoryProvider(providerID: rec.providerID) {
            if let tr = store.trackRecord(scope: .external, identityKey: rec.itemKey) {
                _ = ExternalLibraryPlaybackHelper.playExternalTrack(tr, registry: externalSources)
                return
            }
            let ext = URL(fileURLWithPath: rec.trackTitle).pathExtension
            let fallbackTrack = LocalFileTreeTrackRecord(
                trackIdentityKey: rec.itemKey,
                scopeKey: ExternalLibraryScope.external.scopeKey,
                providerID: rec.providerID,
                instanceID: rec.instanceID,
                twoLetterCode: rec.twoLetterCode,
                directoryPath: rec.rawWorkKey,
                rawWorkKey: rec.rawWorkKey,
                rawTrackKey: rec.trackKey,
                trackTitle: rec.trackTitle,
                fileExt: ext,
                fileSize: nil,
                durationSeconds: nil,
                progress: nil,
                isFavourite: false,
                markedAt: nil,
                updatedAt: rec.endedAt,
                lastPlayedAt: nil,
                lastPosition: nil,
                lastDuration: nil,
                hasCompletedPlayback: false,
                isSourceRemoved: false,
                selfHostedWorkID: nil,
                selfHostedTrackHash: nil,
                mediaStreamUrl: nil,
                artworkURLString: rec.coverURLString
            )
            _ = ExternalLibraryPlaybackHelper.playExternalTrack(fallbackTrack, registry: externalSources)
            return
        }
        let mount = SourceMountIdentity(
            providerID: rec.providerID,
            instanceID: rec.instanceID,
            rawWorkKey: rec.rawWorkKey,
            catalogRJ: rec.catalogRJ,
            sourcePageURL: nil,
            coverURL: rec.coverURLString.flatMap(URL.init(string:)),
            displayTitle: rec.workTitle.isEmpty ? rec.trackTitle : rec.workTitle,
            sourceBadge: rec.twoLetterCode
        )
        if let web = store.webWorkRecord(for: mount.identityKey) {
            selectedWork = web.toWork()
            return
        }
        if let reconstructed = try? Work(
            id: rec.workID,
            title: rec.workTitle.isEmpty ? rec.trackTitle : rec.workTitle,
            sourceId: rec.catalogRJ,
            sourceUrl: nil,
            circleName: rec.circleName.isEmpty ? nil : rec.circleName,
            sourceMount: mount
        ) {
            selectedWork = reconstructed
        }
    }

    private func timelineSessions(forDayKey dayKey: String) -> [TimelineListeningSession] {
        let records = store.externalProjectedSessions(forDayKey: dayKey)
        guard !records.isEmpty else { return [] }
        let cal = Calendar.current
        let mapped: [ListeningSessionRecord] = records.map { r in
            let dummy = ListeningSession(
                sessionID: r.id,
                workID: r.workID,
                trackHash: r.trackKey,
                trackTitle: r.trackTitle,
                startedAt: r.startedAt,
                endedAt: r.endedAt,
                listenSeconds: r.durationSeconds,
                isClosed: true,
                revision: 1,
                createdAt: r.startedAt,
                updatedAt: r.endedAt,
                workTitle: r.workTitle,
                circleName: r.circleName,
                sourceID: r.twoLetterCode,
                lastActiveAt: r.endedAt,
                trackCount: 1,
                completed: false,
                statisticalDay: r.statisticalDay,
                artworkURL: r.coverURLString ?? ""
            )
            return ListeningSessionRecord(from: dummy)
        }
        let grouped = Dictionary(grouping: mapped, by: \.workID)
        var merged: [TimelineListeningSession] = []
        for (_, items) in grouped {
            let sorted = items.sorted { $0.startedAt < $1.startedAt }
            guard let first = sorted.first, let last = sorted.last else { continue }
            let uniqueTracks = Set(sorted.map { $0.trackHash ?? $0.trackTitle }).count
            let totalSec = sorted.reduce(0) { $0 + $1.listenSeconds }
            merged.append(TimelineListeningSession(
                id: last.sessionID,
                workID: first.workID,
                workTitle: first.workTitle.isEmpty ? first.trackTitle : first.workTitle,
                circleName: first.circleName,
                lastTrackTitle: last.trackTitle,
                coverURL: first.artworkURL.isEmpty ? nil : URL(string: first.artworkURL),
                listenSeconds: totalSec,
                trackCount: max(1, uniqueTracks),
                sessionCount: sorted.count,
                sessionIDs: sorted.map(\.sessionID),
                startedAt: first.startedAt,
                endedAt: last.endedAt,
                completed: false,
                sourceID: first.sourceID,
                statisticalDay: cal.isDateInToday(first.startedAt) ? dayKey : first.statisticalDay,
                records: sorted
            ))
        }
        return merged.sorted { $0.startedAt > $1.startedAt }
    }

    private func heatmapSecondsByDay(calendar: Calendar) -> [Date: Double] {
        store.externalProjectedDaySeconds(calendar: calendar)
    }

    private func availableYears(calendar: Calendar) -> [Int] {
        store.externalProjectedYears(calendar: calendar)
    }

    private func formattedDayHeader(_ date: Date, calendar: Calendar) -> String {
        let df = DateFormatter()
        df.calendar = calendar
        df.timeZone = calendar.timeZone
        df.locale = Locale(identifier: NeiroLocalization.currentIdentifier)
        df.dateStyle = .long
        df.timeStyle = .none
        return df.string(from: date)
    }

    private func rhythmSegmentColor(for period: ListeningRhythmPeriod) -> Color {
        switch period {
        case .morning:
            return colorScheme == .dark
                ? Color(red: 143 / 255, green: 163 / 255, blue: 173 / 255)
                : Color(red: 116 / 255, green: 133 / 255, blue: 144 / 255)
        case .afternoon:
            return colorScheme == .dark
                ? Color(red: 106 / 255, green: 174 / 255, blue: 217 / 255)
                : Color(red: 46 / 255, green: 114 / 255, blue: 163 / 255)
        case .evening:
            return colorScheme == .dark
                ? Color(red: 229 / 255, green: 152 / 255, blue: 114 / 255)
                : Color(red: 201 / 255, green: 100 / 255, blue: 59 / 255)
        case .lateNight:
            return NeiroTheme.accentCrimson
        }
    }

    private func rhythmBarColor(for period: ListeningRhythmPeriod) -> Color {
        switch period {
        case .morning: return rhythmSegmentColor(for: .morning).opacity(0.42)
        case .afternoon: return rhythmSegmentColor(for: .afternoon).opacity(0.56)
        case .evening: return rhythmSegmentColor(for: .evening).opacity(0.82)
        case .lateNight: return NeiroTheme.accentCrimson
        }
    }

    private func rhythmAccentTextColor(for period: ListeningRhythmPeriod) -> Color {
        period == .lateNight ? NeiroTheme.accentText : rhythmSegmentColor(for: period)
    }
}

private enum RelativeDateFormatterHelper {
    static func string(for date: Date, relativeTo now: Date = Date()) -> String {
        formatRelativeDate(date, relativeTo: now)
    }
}

enum ExternalRemovedRecordConfirmation {
    @MainActor
    static func present(
        title: String,
        isWebWork: Bool,
        floatingPanel: FloatingPanelCoordinator,
        onConfirm: @escaping () -> Void
    ) {
        let detailKey = isWebWork
            ? "该作品在原站点中已不可访问，是否清理本机记录？"
            : "该文件在原目录中已不可访问，是否清理本机记录？"
        floatingPanel.present(FloatingConfirmationPanel(
            title: "已移除",
            message: "\(title)\n\(NeiroLocalization.string(detailKey))",
            confirmTitle: "清理",
            cancelTitle: "取消",
            onConfirm: {
                onConfirm()
                floatingPanel.dismiss()
            },
            onCancel: { floatingPanel.dismiss() }
        ))
    }
}

// MARK: - 设置半屏模式下的外源个人记录汇总页（方案 A：复用现成外源记录与统计子页）

struct ExternalSettingsLibraryHubView: View {
    let providerID: String

    @Environment(\.dismiss) private var dismiss
    @Environment(AvatarStore.self) private var avatarStore: AvatarStore?
    @State private var showFavourites = false
    @State private var showMyProgress = false
    @State private var showPlaylists = false
    @State private var showStatistics = false

    private let store = ExternalPersonalLibraryStore.shared

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                summaryHeader
                ExternalContinueListeningSection()
                historySection
            }
            .padding(.horizontal, 20)
            .padding(.top, TransparentHeaderStyle.secondary.slotHeight)
            .miniPlayerContentPadding()
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize)
        .transparentHeader(.secondary, NeiroLocalization.string("外源记录"), onBack: { dismiss() })
        .background(NeiroTheme.background, ignoresSafeAreaEdges: .bottom)
        .navigationDestination(isPresented: $showFavourites) {
            ExternalFavouritesView()
        }
        .navigationDestination(isPresented: $showMyProgress) {
            ExternalMyProgressView()
        }
        .navigationDestination(isPresented: $showPlaylists) {
            LocalPersonalPlaylistsView(scope: .external)
        }
        .navigationDestination(isPresented: $showStatistics) {
            ExternalListeningStatisticsView()
        }
    }

    private var summaryHeader: some View {
        let _ = avatarStore?.avatarRevision
        let siteAvatar = avatarStore?.exositeAvatar(preferredLegacyProviderID: providerID)
            ?? AvatarStore.savedAvatarImage(forAccountKey: AvatarStore.exositeAccountKey)
            ?? AvatarStore.savedAvatarImage(forAccountKey: AvatarStore.externalAccountKey(providerID: providerID))
        let siteCode = ExternalSourceID.twoLetterCode(for: providerID)
        let subtitleText = AccountSummaryFormatter.compactSubtitle(
            seconds: store.totalExternalListeningSeconds,
            ownedPlaylistCount: store.playlists(for: .external).count
        )
        return HStack(spacing: 14) {
            if let siteAvatar {
                AvatarView(
                    image: siteAvatar,
                    size: 52,
                    shapeKind: .roundedSquare(14),
                    strokeWidth: 0.5,
                    strokeColor: NeiroTheme.hairline,
                    shadowColor: .clear,
                    shadowRadius: 0,
                    shadowY: 0
                )
            } else {
                Image(systemName: SettingsSymbol.externalSources.systemName)
                    .symbolVariant(.none)
                    .font(.system(size: 27, weight: .regular))
                    .foregroundStyle(NeiroTheme.textPrimary)
                    .frame(width: 52, height: 52)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: "Exosite")
                    .font(.headline)
                    .foregroundStyle(NeiroTheme.textPrimary)
                    .lineLimit(1)
                Text(verbatim: "\(siteCode) · \(subtitleText)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(NeiroTheme.textTertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .neiroCardSurface(cornerRadius: 16)
    }

    private var historySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("收藏与历史")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(NeiroTheme.textSecondary)
                .padding(.horizontal, 4)
            VStack(spacing: 0) {
                navRow(icon: "heart", titleKey: "我的收藏") {
                    showFavourites = true
                }
                Divider().padding(.leading, 54)
                navRow(icon: SettingsSymbol.progress.systemName, titleKey: SettingsSymbol.progress.localizationKey) {
                    showMyProgress = true
                }
                Divider().padding(.leading, 54)
                navRow(icon: "music.note.list", titleKey: "播放列表") {
                    showPlaylists = true
                }
                Divider().padding(.leading, 54)
                navRow(icon: "chart.bar", titleKey: "收听统计") {
                    showStatistics = true
                }
            }
            .neiroCardSurface(cornerRadius: 12)
        }
    }

    private func navRow(icon: String, titleKey: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .symbolVariant(.none)
                    .font(.system(size: 20))
                    .foregroundStyle(NeiroTheme.accentText)
                    .frame(width: 28)
                Text(LocalizedStringKey(titleKey))
                    .font(.body.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textPrimary)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 12))
                    .foregroundStyle(NeiroTheme.textTertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
