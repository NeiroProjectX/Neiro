import SwiftUI

/// 外源网页作品或文件树单首曲目的本机进度标记表单，字体、留白、描边与 `WorkContextProgressView` 严格对齐。
struct LocalPersonalProgressSheet: View {
    enum Target {
        case webWork(Work)
        case fileTreeTrack(
            scope: ExternalLibraryScope,
            providerID: String,
            instanceID: String,
            twoLetterCode: String,
            directoryPath: String,
            rawWorkKey: String,
            node: TrackNode,
            selfHostedWorkID: Int?,
            artworkURLString: String? = nil
        )
    }

    let target: Target
    var onCompleted: (() -> Void)? = nil

    @Environment(FloatingPanelCoordinator.self) private var floatingPanel
    private let store = ExternalPersonalLibraryStore.shared

    private var currentProgress: ReviewProgress? {
        switch target {
        case .webWork(let work):
            return store.webWorkProgress(work)
        case .fileTreeTrack(let scope, let providerID, let instanceID, _, _, let rawWorkKey, let node, _, _):
            guard let rawTrackKey = node.sourceTrackMount?.rawTrackKey ?? node.hash ?? (node.mediaStreamUrl ?? node.title).nilIfEmptyLocal else {
                return nil
            }
            let key = store.trackIdentityKey(
                scope: scope,
                providerID: providerID,
                instanceID: instanceID,
                rawWorkKey: rawWorkKey,
                rawTrackKey: rawTrackKey
            )
            return store.trackRecord(scope: scope, identityKey: key)?.progress
        }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 6) {
                progressRow(nil, label: "未标记", icon: "circle", selected: currentProgress == nil)
                ForEach(ReviewProgress.allCases) { p in
                    progressRow(p, label: p.localizedKey, icon: p.iconName, selected: currentProgress == p)
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 8)
            .padding(.bottom, 24)
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollIndicators(.hidden)
        .background(NeiroTheme.background)
        .neiroSheetHeader(title: NeiroLocalization.string("标记进度"))
    }

    private func progressRow(
        _ progress: ReviewProgress?,
        label: LocalizedStringKey,
        icon: String,
        selected: Bool
    ) -> some View {
        Button {
            applyProgress(progress)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .symbolVariant(.none)
                    .font(.body.weight(selected ? .semibold : .regular))
                    .frame(width: 22)
                Text(label)
                    .font(.body.weight(selected ? .bold : .medium))
                Spacer()
                if selected {
                    Image(systemName: "checkmark")
                        .font(.subheadline.weight(.bold))
                }
            }
            .foregroundStyle(selected ? NeiroTheme.accentText : NeiroTheme.textPrimary)
            .padding(.horizontal, 14)
            .frame(minHeight: 46)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(selected ? Color.clear : NeiroTheme.surface)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        selected ? NeiroTheme.accentText : NeiroTheme.hairline,
                        lineWidth: selected ? 1.5 : 0.6
                    )
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(label))
        .accessibilityValue(NeiroLocalization.string(selected ? "已选中" : ""))
    }

    private func applyProgress(_ progress: ReviewProgress?) {
        switch target {
        case .webWork(let work):
            store.setWebWorkProgress(progress, for: work)
        case .fileTreeTrack(let scope, let providerID, let instanceID, let twoLetterCode, let directoryPath, let rawWorkKey, let node, let selfHostedWorkID, let artworkURLString):
            store.setFileTreeTrackProgress(
                scope: scope,
                providerID: providerID,
                instanceID: instanceID,
                twoLetterCode: twoLetterCode,
                directoryPath: directoryPath,
                rawWorkKey: rawWorkKey,
                node: node,
                progress: progress,
                selfHostedWorkID: selfHostedWorkID,
                artworkURLString: artworkURLString
            )
        }
        NeiroHaptics.notification(.success)
        floatingPanel.dismiss()
        onCompleted?()
    }
}

/// 外源网页作品或文件树单首曲目的本机播放列表加入表单，视觉与 `AddToPlaylistSheet` 完全对齐。
struct LocalPersonalAddToPlaylistSheet: View {
    let scope: ExternalLibraryScope
    let entryKinds: [LocalPersonalPlaylistEntry.Kind]
    var ensurePersistedRecord: (() -> Void)? = nil
    var onCompleted: (() -> Void)? = nil

    init(
        scope: ExternalLibraryScope,
        entryKind: LocalPersonalPlaylistEntry.Kind,
        ensurePersistedRecord: (() -> Void)? = nil,
        onCompleted: (() -> Void)? = nil
    ) {
        self.scope = scope
        self.entryKinds = [entryKind]
        self.ensurePersistedRecord = ensurePersistedRecord
        self.onCompleted = onCompleted
    }

    init(
        scope: ExternalLibraryScope,
        entryKinds: [LocalPersonalPlaylistEntry.Kind],
        ensurePersistedRecord: (() -> Void)? = nil,
        onCompleted: (() -> Void)? = nil
    ) {
        self.scope = scope
        self.entryKinds = entryKinds
        self.ensurePersistedRecord = ensurePersistedRecord
        self.onCompleted = onCompleted
    }

    @State private var mode: Mode = .list
    @State private var newTitle = ""
    @State private var newDescription = ""
    private let store = ExternalPersonalLibraryStore.shared

    private enum Mode { case list, create }

    private var entryStableKeys: [String] {
        entryKinds.map { LocalPersonalPlaylistEntry(kind: $0, addedAt: Date()).stableKey }
    }

    private var playlists: [LocalPersonalPlaylist] {
        store.playlists(for: scope)
    }

    var body: some View {
        Group {
            if mode == .create {
                createModeView
            } else {
                listModeView
            }
        }
    }

    private var listModeView: some View {
        ScrollView {
            VStack(spacing: 10) {
                createRow
                if playlists.isEmpty {
                    EmptyStateView(
                        title: "暂无播放列表",
                        systemImage: "rectangle.stack",
                        message: "点上方即可创建"
                    )
                    .padding(.vertical, 24)
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(playlists.enumerated()), id: \.element.id) { index, pl in
                            playlistRow(pl)
                            if index < playlists.count - 1 {
                                Divider().padding(.leading, 64)
                            }
                        }
                    }
                    .background(NeiroTheme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(NeiroTheme.hairline, lineWidth: 0.6)
                    }
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 10)
            .padding(.bottom, 24)
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollIndicators(.hidden)
        .background(NeiroTheme.background)
        .neiroSheetHeader(title: NeiroLocalization.string("加入播放列表"))
    }

    private var createModeView: some View {
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("名称")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(NeiroTheme.textSecondary)
                    TextField("输入播放列表名称", text: $newTitle)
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
                    TextField("描述", text: $newDescription, axis: .vertical)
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
            title: NeiroLocalization.string("新建播放列表"),
            leading: {
                Button {
                    newTitle = ""
                    newDescription = ""
                    mode = .list
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(FloatingPanelTheme.secondaryText)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("返回列表")
            },
            trailing: {
                Button("创建") {
                    guard !trimmed.isEmpty else { return }
                    ensurePersistedRecord?()
                    let created = store.createPlaylist(
                        title: trimmed,
                        description: newDescription,
                        scope: scope
                    )
                    for kind in entryKinds {
                        store.addEntry(kind, toPlaylist: created.id, scope: scope)
                    }
                    newTitle = ""
                    newDescription = ""
                    mode = .list
                    NeiroHaptics.notification(.success)
                    onCompleted?()
                }
                .buttonStyle(NeiroTextActionStyle())
                .disabled(trimmed.isEmpty)
            }
        )
    }

    private var createRow: some View {
        Button {
            mode = .create
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(NeiroTheme.accentCrimson)
                    Image(systemName: "plus")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.white)
                }
                .frame(width: 38, height: 38)
                Text("新建播放列表")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(NeiroTheme.accentText)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textTertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(minHeight: 56)
            .background(NeiroTheme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(NeiroTheme.hairline, lineWidth: 0.6)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("新建播放列表")
    }

    private func playlistRow(_ pl: LocalPersonalPlaylist) -> some View {
        let keys = entryStableKeys
        let isMember = !keys.isEmpty && keys.allSatisfy { store.containsEntry($0, inPlaylist: pl.id, scope: scope) }
        return Button {
            ensurePersistedRecord?()
            if isMember {
                for k in keys {
                    store.removeEntry(stableKey: k, fromPlaylist: pl.id, scope: scope)
                }
            } else {
                for kind in entryKinds {
                    store.addEntry(kind, toPlaylist: pl.id, scope: scope)
                }
            }
            NeiroHaptics.impact(.light)
            onCompleted?()
        } label: {
            HStack(spacing: 12) {
                LocalPlaylistThumbView(playlist: pl, scope: scope, size: 40, cornerRadius: 8)
                VStack(alignment: .leading, spacing: 3) {
                    Text(pl.title)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(NeiroTheme.textPrimary)
                        .lineLimit(1)
                    Text("\(pl.entries.count) 个作品")
                        .font(.caption)
                        .foregroundStyle(NeiroTheme.textSecondary)
                        .monospacedDigit()
                }
                Spacer(minLength: 8)
                Text(isMember ? "已加入" : "加入")
                    .modifier(LocalPlaylistMembershipChipModifier(isActive: isMember))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(minHeight: 58)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// 共用的文件树音轨长按交互修饰器（零行尾按钮污染，手势与主站作品卡片一致）。
struct FileTreeTrackLongPressModifier: ViewModifier {
    let scope: ExternalLibraryScope
    let providerID: String
    let instanceID: String
    let twoLetterCode: String
    let directoryPath: String
    let rawWorkKey: String
    let node: TrackNode
    let selfHostedWorkID: Int?
    let subtitleLine: String
    var artworkURLString: String? = nil
    var isSourceRemoved: Bool = false
    var showsMarkingActions: Bool = true
    var onOpenDirectory: (() -> Void)? = nil
    var removeRecordTitle: LocalizedStringKey = "移除记录"
    var onRemoveRecord: (() -> Void)? = nil
    let onPrimaryTap: () -> Void

    @Environment(FloatingPanelCoordinator.self) private var floatingPanel: FloatingPanelCoordinator?
    @Environment(\.sourceRequestContext) private var currentRequestContext
    @State private var isMenuPresented = false
    private let store = ExternalPersonalLibraryStore.shared

    private var trackIdentityKey: String? {
        guard let rawTrackKey = node.sourceTrackMount?.rawTrackKey ?? node.hash ?? (node.mediaStreamUrl ?? node.title).nilIfEmptyLocal else {
            return nil
        }
        return store.trackIdentityKey(
            scope: scope,
            providerID: providerID,
            instanceID: instanceID,
            rawWorkKey: rawWorkKey,
            rawTrackKey: rawTrackKey
        )
    }

    private var existingRecord: LocalFileTreeTrackRecord? {
        guard let key = trackIdentityKey else { return nil }
        return store.trackRecord(scope: scope, identityKey: key)
    }

    func body(content: Content) -> some View {
        let displayTitle = TrackNodeFileStyle.displayTitle(for: node)
        content
            .neiroContextActivation(
                onOpen: onPrimaryTap,
                minimumDuration: 0.35,
                onLongPress: {
                    NeiroHaptics.impact(.medium)
                    isMenuPresented = true
                }
            )
            .accessibilityAction(named: Text("更多操作")) { isMenuPresented = true }
            .neiroCompactPopover(
                isPresented: $isMenuPresented,
                preview: isMenuPresented ? AnyView(previewCard(title: displayTitle)) : nil,
                presentationStyle: .work,
                appearance: .compactActions
            ) {
                if isMenuPresented {
                    menuContent(title: displayTitle)
                }
            }
    }

    private func previewCard(title: String) -> some View {
        let fallbackImg: UIImage? = {
            if isSourceRemoved {
                return UIImage(named: "NeiroLogo")
            }
            if case .selfHosted(let serverID) = scope {
                return ExternalFallbackArtwork.selfHostedDirectoryFallbackImage(serverID: serverID)
            }
            return ExternalFallbackArtwork.image(forProviderID: providerID, instanceID: instanceID)
        }()
        return VStack(alignment: .leading, spacing: 5) {
            if isSourceRemoved {
                HStack(spacing: 6) {
                    Text("已移除")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(NeiroTheme.accentText)
                    Spacer(minLength: 4)
                    if !twoLetterCode.isEmpty {
                        Text(verbatim: twoLetterCode)
                            .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(NeiroTheme.textTertiary)
                    }
                }
            }
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(isSourceRemoved ? NeiroTheme.textSecondary : NeiroTheme.textPrimary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if !subtitleLine.isEmpty || !directoryPath.isEmpty {
                HStack(spacing: 8) {
                    if !directoryPath.isEmpty {
                        Text(directoryPath)
                            .font(.caption2)
                            .foregroundStyle(isSourceRemoved ? NeiroTheme.textTertiary : NeiroTheme.infoText)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Spacer(minLength: 4)
                    if !subtitleLine.isEmpty {
                        Text(subtitleLine)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(NeiroTheme.textTertiary)
                            .lineLimit(1)
                    }
                }
            }
        }
        .padding(.leading, 84)
        .padding(.trailing, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: 320, minHeight: 74, alignment: .leading)
        .background(alignment: .leading) {
            NeiroInsetGradientArtworkLayer(
                url: isSourceRemoved ? nil : artworkURLString.flatMap(URL.init(string:)),
                targetPointSize: CGSize(width: 200, height: 150),
                inset: 6,
                cornerRadius: 6,
                maxArtworkWidth: 94,
                widthRatio: 0.36,
                fallbackImage: fallbackImg
            )
            .environment(\.sourceRequestContext, scope == .external ? .external : currentRequestContext)
            .opacity(isSourceRemoved ? 0.68 : 1.0)
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    @ViewBuilder
    private func menuContent(title: String) -> some View {
        if showsMarkingActions {
            let isFav = existingRecord?.isFavourite == true
            let progress = existingRecord?.progress
            NeiroMenuButton(isFav ? "取消收藏" : "收藏此首",
                            systemImage: isFav ? "heart.fill" : "heart",
                            trailingImage: true) {
                store.toggleFileTreeTrackFavourite(
                    scope: scope,
                    providerID: providerID,
                    instanceID: instanceID,
                    twoLetterCode: twoLetterCode,
                    directoryPath: directoryPath,
                    rawWorkKey: rawWorkKey,
                    node: node,
                    selfHostedWorkID: selfHostedWorkID,
                    artworkURLString: artworkURLString
                )
                NeiroHaptics.impact(.light)
            }
            Divider()
            NeiroMenuButton(LocalizedStringKey(progress?.workMenuLocalizationKey ?? WorkContextAction.mark.title),
                            systemImage: progress?.iconName ?? WorkContextAction.mark.systemImage,
                            trailingImage: true) {
                floatingPanel?.presentSheet(
                    LocalPersonalProgressSheet(target: .fileTreeTrack(
                        scope: scope,
                        providerID: providerID,
                        instanceID: instanceID,
                        twoLetterCode: twoLetterCode,
                        directoryPath: directoryPath,
                        rawWorkKey: rawWorkKey,
                        node: node,
                        selfHostedWorkID: selfHostedWorkID,
                        artworkURLString: artworkURLString
                    )),
                    detents: [.height(390), .medium]
                )
            }
            Divider()
            let isInPlaylist = trackIdentityKey.map {
                let entryKey = LocalPersonalPlaylistEntry(
                    kind: .fileTreeTrack(identityKey: $0),
                    addedAt: .distantPast
                ).stableKey
                return store.playlistMembershipCount(for: entryKey, scope: scope) > 0
            } ?? (onRemoveRecord != nil)
            NeiroMenuButton(isInPlaylist ? LocalizedStringKey("已加入播放列表") : LocalizedStringKey("加入播放列表"),
                            systemImage: isInPlaylist ? "rectangle.stack.fill" : WorkContextAction.addToPlaylist.systemImage,
                            trailingImage: true) {
                guard let key = trackIdentityKey else { return }
                floatingPanel?.presentSheet(
                    LocalPersonalAddToPlaylistSheet(
                        scope: scope,
                        entryKind: .fileTreeTrack(identityKey: key),
                        ensurePersistedRecord: {
                            store.ensureFileTreeTrackPersisted(
                                scope: scope,
                                providerID: providerID,
                                instanceID: instanceID,
                                twoLetterCode: twoLetterCode,
                                directoryPath: directoryPath,
                                rawWorkKey: rawWorkKey,
                                node: node,
                                selfHostedWorkID: selfHostedWorkID,
                                artworkURLString: artworkURLString
                            )
                        }
                    ),
                    detents: [.medium, .large]
                )
            }
            Divider()
        }
        if let onOpenDirectory {
            NeiroMenuButton("前往所在目录", systemImage: "folder", trailingImage: true) {
                onOpenDirectory()
            }
            Divider()
        }
        NeiroMenuButton("复制标题", systemImage: "doc.on.doc", trailingImage: true) {
            ClipboardFeedback.copy(title, message: "已复制标题")
        }
        if let onRemoveRecord {
            Divider()
            NeiroMenuButton(removeRecordTitle, systemImage: "trash", role: .destructive, trailingImage: true) {
                onRemoveRecord()
            }
        }
    }
}

/// 文件树音轨行尾内联标识上下文。
struct FileTreeTrackMarkingContext {
    let scope: ExternalLibraryScope
    let providerID: String
    let instanceID: String
    let twoLetterCode: String
    let directoryPath: String
    let rawWorkKey: String
    let selfHostedWorkID: Int?
    var artworkURLString: String? = nil

    @MainActor
    func statusSummary(for node: TrackNode) -> (
        progress: ReviewProgress?,
        isFavourite: Bool,
        listenedLabel: (text: String, isCompleted: Bool)?,
        resumePosition: Double?
    ) {
        let store = ExternalPersonalLibraryStore.shared
        guard let rawTrackKey = node.sourceTrackMount?.rawTrackKey ?? node.hash ?? (node.mediaStreamUrl ?? node.title).nilIfEmptyLocal else {
            return (nil, false, nil, nil)
        }
        let key = store.trackIdentityKey(
            scope: scope,
            providerID: providerID,
            instanceID: instanceID,
            rawWorkKey: rawWorkKey,
            rawTrackKey: rawTrackKey
        )
        let record = store.trackRecord(scope: scope, identityKey: key)
        let listened = record?.formattedListenedStatusLabel
        let resume = record?.validResumePosition
        return (record?.progress, record?.isFavourite == true, listened, resume)
    }

    @MainActor
    func hasCompletedPlayback(for node: TrackNode) -> Bool {
        let store = ExternalPersonalLibraryStore.shared
        guard let rawTrackKey = node.sourceTrackMount?.rawTrackKey ?? node.hash ?? (node.mediaStreamUrl ?? node.title).nilIfEmptyLocal else {
            return false
        }
        let key = store.trackIdentityKey(
            scope: scope,
            providerID: providerID,
            instanceID: instanceID,
            rawWorkKey: rawWorkKey,
            rawTrackKey: rawTrackKey
        )
        return store.trackRecord(scope: scope, identityKey: key)?.hasCompletedPlayback == true
    }
}

/// 本地播放列表方形圆角缩略图（仅纯列表保留封面或站点兜底，彻底取消左下角角标堆叠）。
struct LocalPlaylistThumbView: View {
    let playlist: LocalPersonalPlaylist
    let scope: ExternalLibraryScope
    var size: CGFloat = 56
    var cornerRadius: CGFloat = 10

    @Environment(\.sourceRequestContext) private var currentRequestContext
    private let store = ExternalPersonalLibraryStore.shared

    private var resolvedThumb: (url: URL?, fallback: UIImage?, removed: Bool) {
        var firstFallback: UIImage? = nil
        var firstRemoved = false
        for entry in playlist.entries {
            switch entry.kind {
            case .webWork(let key):
                if let web = store.webWorkRecord(for: key) {
                    if let url = web.coverURLString.flatMap(URL.init(string:)) {
                        return (url, web.isSourceRemoved ? UIImage(named: "NeiroLogo") : nil, web.isSourceRemoved)
                    }
                    if firstFallback == nil {
                        firstFallback = ExternalFallbackArtwork.cardFallbackImage(for: web.toWork(), isSourceRemoved: web.isSourceRemoved)
                        firstRemoved = web.isSourceRemoved
                    }
                }
            case .fileTreeTrack(let key):
                if let tr = store.trackRecord(scope: scope, identityKey: key) {
                    if let url = tr.artworkURLString.flatMap(URL.init(string:)) {
                        return (url, ExternalFallbackArtwork.trackRowFallbackImage(for: tr), tr.isSourceRemoved)
                    }
                    if firstFallback == nil {
                        firstFallback = ExternalFallbackArtwork.trackRowFallbackImage(for: tr)
                        firstRemoved = tr.isSourceRemoved
                    }
                }
            case .catalogWork:
                break
            }
        }
        return (nil, firstFallback, firstRemoved)
    }

    var body: some View {
        let thumb = resolvedThumb
        Group {
            if let url = thumb.url {
                RemoteImage(
                    url: url,
                    contentMode: .fill,
                    targetPointSize: CGSize(width: size * 2, height: size * 2),
                    fallbackImage: thumb.fallback
                )
                .environment(\.sourceRequestContext, scope == .external ? .external : currentRequestContext)
            } else if let fallback = thumb.fallback {
                Image(uiImage: fallback)
                    .resizable()
                    .scaledToFill()
                    .opacity(thumb.removed ? 0.68 : 1.0)
            } else {
                Image("NeiroLogo")
                    .resizable()
                    .interpolation(.high)
                    .scaledToFill()
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(NeiroTheme.hairline, lineWidth: 0.5)
        }
    }
}

private struct LocalPlaylistMembershipChipModifier: ViewModifier {
    let isActive: Bool

    func body(content: Content) -> some View {
        content
            .font(.system(size: 12, weight: isActive ? .bold : .semibold))
            .foregroundStyle(isActive ? Color.white : FloatingPanelTheme.primaryText)
            .lineLimit(1)
            .padding(.horizontal, 12)
            .frame(height: 28)
            .background(
                RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous)
                    .fill(isActive ? NeiroTheme.accentCrimson : FloatingPanelTheme.secondaryActionFill)
            )
            .overlay {
                if !isActive {
                    RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous)
                        .strokeBorder(FloatingPanelTheme.separator, lineWidth: 0.6)
                }
            }
    }
}

private extension String {
    var nilIfEmptyLocal: String? {
        let t = trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }
}
