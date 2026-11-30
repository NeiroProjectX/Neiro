import SwiftUI
import UIKit

/// 以面包屑导航浏览作品文件树，播放音频并预览其他附件。
struct FileBrowserView: View {
    let nodes: [TrackNode]
    var isExternalSource = false
    var sourceMount: SourceMountIdentity? = nil
    var isSourceLoading = false
    var directoryLoadState: (([Int]) -> ExternalDirectoryLoadState)? = nil
    var onPlay: ((TrackNode, [Int]) -> Void)? = nil
    var onOpenFile: ((TrackNode) -> Void)? = nil
    /// 进入尚未加载的目录时上报该目录的绝对路径，由上层补齐子节点。
    var onLoadFolder: (([Int]) -> Void)? = nil

    /// 偏好目录路径。由上层动态传入，变化时通过 onChange 应用。
    var preferredPath: [Int] = []

    /// 选择状态由上层持有，切换目录或懒加载重建本视图时不丢失。
    var selection: Binding<WorkCacheSelectionState>? = nil
    /// 提交缓存：已选缓存身份与是否锁定保留。
    var onStartCaching: (([AudioCacheKey], _ pinned: Bool) -> Void)? = nil
    var cachingBusy = false
    /// 缓存结果提示条文案；非空时渲染在管理栏下方，仅主站来源注入。
    var cacheStatusText: String? = nil
    /// 提示条点按消除回调；消除与自动消失逻辑由上层持有。
    var onDismissCacheStatus: (() -> Void)? = nil
    /// 已听完曲目的 hash 集合；非空时在曲目元数据行展示弱化「已听完」标记。
    var listenedTrackHashes: Set<String> = []

    /// 跨页面缓存进度快照；未注入时不渲染行尾缓存状态。
    @Environment(\.audioCacheProgressStore) private var cacheProgressStore

    @State private var path: [Int] = []
    @State private var contentOpacity: Double = 1.0
    @State private var switchGeneration = 0
    /// 用户是否手动切换过目录。手动导航后不再自动应用偏好目录。
    @State private var hasUserNavigated = false
    /// 当前切换任务引用，新切换先 cancel 旧 task，避免重叠淡入淡出。
    @State private var switchTask: Task<Void, Never>?
    /// 缓存管理态；外源来源不渲染入口，该状态不生效。
    @State private var isManaging = false

    /// 首选入口：`preferredPath` 可在每次求值时变化。
    init(
        nodes: [TrackNode],
        preferredPath: [Int],
        isExternalSource: Bool = false,
        sourceMount: SourceMountIdentity? = nil,
        isSourceLoading: Bool = false,
        directoryLoadState: (([Int]) -> ExternalDirectoryLoadState)? = nil,
        onPlay: ((TrackNode, [Int]) -> Void)? = nil,
        onOpenFile: ((TrackNode) -> Void)? = nil,
        onLoadFolder: (([Int]) -> Void)? = nil,
        selection: Binding<WorkCacheSelectionState>? = nil,
        onStartCaching: (([AudioCacheKey], _ pinned: Bool) -> Void)? = nil,
        cachingBusy: Bool = false,
        cacheStatusText: String? = nil,
        onDismissCacheStatus: (() -> Void)? = nil,
        listenedTrackHashes: Set<String> = []
    ) {
        self.nodes = nodes
        self.preferredPath = preferredPath
        self.isExternalSource = isExternalSource
        self.sourceMount = sourceMount
        self.isSourceLoading = isSourceLoading
        self.directoryLoadState = directoryLoadState
        self.onPlay = onPlay
        self.onOpenFile = onOpenFile
        self.onLoadFolder = onLoadFolder
        self.selection = selection
        self.onStartCaching = onStartCaching
        self.cachingBusy = cachingBusy
        self.cacheStatusText = cacheStatusText
        self.onDismissCacheStatus = onDismissCacheStatus
        self.listenedTrackHashes = listenedTrackHashes
        _path = State(initialValue: Self.directoryPath(preferredPath, in: nodes) ?? [])
    }

    /// 便捷初始化入口，将 `initialPath` 作为偏好目录传入。
    init(
        nodes: [TrackNode],
        initialPath: [Int] = [],
        isExternalSource: Bool = false,
        sourceMount: SourceMountIdentity? = nil,
        isSourceLoading: Bool = false,
        directoryLoadState: (([Int]) -> ExternalDirectoryLoadState)? = nil,
        onPlay: ((TrackNode, [Int]) -> Void)? = nil,
        onOpenFile: ((TrackNode) -> Void)? = nil,
        onLoadFolder: (([Int]) -> Void)? = nil,
        selection: Binding<WorkCacheSelectionState>? = nil,
        onStartCaching: (([AudioCacheKey], _ pinned: Bool) -> Void)? = nil,
        cachingBusy: Bool = false,
        cacheStatusText: String? = nil,
        onDismissCacheStatus: (() -> Void)? = nil,
        listenedTrackHashes: Set<String> = []
    ) {
        self.init(nodes: nodes, preferredPath: initialPath, isExternalSource: isExternalSource,
                  sourceMount: sourceMount, isSourceLoading: isSourceLoading,
                  directoryLoadState: directoryLoadState, onPlay: onPlay,
                  onOpenFile: onOpenFile, onLoadFolder: onLoadFolder,
                  selection: selection, onStartCaching: onStartCaching, cachingBusy: cachingBusy,
                  cacheStatusText: cacheStatusText, onDismissCacheStatus: onDismissCacheStatus,
                  listenedTrackHashes: listenedTrackHashes)
    }

    /// 只有当前树中真实存在的目录才可使用；空路径代表根目录且始终可用。
    private static func directoryPath(_ candidate: [Int], in tree: [TrackNode]) -> [Int]? {
        TrackNode.nodes(at: candidate, in: tree) == nil ? nil : candidate
    }

    private var currentNodes: [TrackNode] {
        TrackNode.nodes(at: path, in: nodes) ?? []
    }

    private var currentDirectoryLoadState: ExternalDirectoryLoadState {
        directoryLoadState?(path) ?? .loaded
    }

    private var showsBreadcrumb: Bool {
        !isExternalSource || !path.isEmpty || nodes.contains(where: \.isFolder)
    }

    /// 当前选择状态快照；未注入时管理控件整体不渲染。
    private var cacheSelection: WorkCacheSelectionState? { selection?.wrappedValue }

    /// 缓存控件可见性：仅主站来源且已注入选择状态。
    private var showsCacheControls: Bool {
        sourceMount == nil && !isExternalSource && selection != nil
    }

    /// 管理态仅在控件可见时生效，避免来源切换后残留管理栏与勾选圈。
    private var isManagingActive: Bool { isManaging && showsCacheControls }

    /// 已选总字节文本；大小未知时留空，由管理栏只显示条目数。
    private var selectedBytesText: String {
        guard let bytes = cacheSelection?.selectedTotalBytes, bytes > 0 else { return "" }
        return ByteFormatter.humanReadable(bytes)
    }

    /// 行勾选态；文件夹按子树内可缓存音频是否均已选中判定，无可用音频一律未选。
    private func isNodeSelected(_ node: TrackNode) -> Bool {
        guard let state = cacheSelection else { return false }
        if node.isFolder {
            guard node.containsSelectableAudio else { return false }
            let hashes = node.flattenAudio().compactMap { audio -> String? in
                guard let hash = audio.hash, !hash.isEmpty else { return nil }
                return hash
            }
            return hashes.allSatisfy { state.isSelected(hash: $0) }
        }
        guard let hash = node.hash, !hash.isEmpty else { return false }
        return state.isSelected(hash: hash)
    }

    /// 行内缓存状态：仅在已缓存或正在缓存时返回，未缓存行返回 nil 不呈现任何图形。
    /// 未缓存行不画空心圈，避免整屏圆圈噪声；管理态下也不会与行首 20pt 勾选圈形成同行双圈。
    /// 数据来自后台批量对账发布的进度快照，逐行只做 O(1) 查表，不查盘。
    private func cacheStatus(for node: TrackNode) -> (fraction: Double?, isReady: Bool)? {
        guard node.isAudio, let store = cacheProgressStore,
              let workID = cacheSelection?.workID,
              let hash = node.hash, !hash.isEmpty,
              let key = AudioCacheKey(workId: workID, hash: hash) else { return nil }
        let fraction = store.fraction(for: key)
        let isReady = store.isReady(key)
        guard isReady || fraction != nil else { return nil }
        return (fraction: fraction, isReady: isReady)
    }

    /// 切换缓存管理态；进入时自动清除已完整缓存条目的勾选，避免用户二次手动反选。
    private func toggleManaging() {
        if !isManaging {
            purgeReadyFromSelection()
        }
        withAnimation(.easeInOut(duration: 0.18)) { isManaging.toggle() }
    }

    /// 从当前选择集合中剔除已就绪（已完整缓存）的项目。
    private func purgeReadyFromSelection() {
        guard let store = cacheProgressStore,
              let workID = cacheSelection?.workID,
              var state = selection?.wrappedValue else { return }
        for hash in state.selectedHashes {
            if let key = AudioCacheKey(workId: workID, hash: hash), store.isReady(key) {
                state.toggle(hash: hash)
            }
        }
        selection?.wrappedValue = state
    }

    /// 节点选择取反；文件夹全选时自动排除已缓存完成的音轨，无需手动逐个取消。
    private func toggleSelection(for node: TrackNode) {
        guard var state = selection?.wrappedValue else { return }
        if node.isFolder {
            let audios = node.flattenAudio()
            guard !audios.isEmpty else { return }
            let uncompleted = audios.compactMap { audio -> (String, TrackNode)? in
                guard let hash = audio.hash, !hash.isEmpty else { return nil }
                if let store = cacheProgressStore,
                   let key = AudioCacheKey(workId: state.workID, hash: hash),
                   store.isReady(key) {
                    return nil
                }
                return (hash, audio)
            }
            guard !uncompleted.isEmpty else { return }
            let hashes = Set(uncompleted.map(\.0))
            if hashes.allSatisfy({ state.isSelected(hash: $0) }) {
                for (h, _) in uncompleted { state.toggle(hash: h) }
            } else {
                for (h, audio) in uncompleted {
                    if !state.isSelected(hash: h) {
                        state.toggle(node: audio)
                    }
                }
            }
        } else {
            state.toggle(node: node)
        }
        selection?.wrappedValue = state
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if showsBreadcrumb {
                HStack(spacing: 8) {
                    breadcrumb
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if showsCacheControls {
                        // 常态为与面包屑文件夹同规格的线框图标；管理态改用「完成」文字，不用图标表达退出管理。
                        if isManaging {
                            Button {
                                toggleManaging()
                            } label: {
                                // 与面包屑 ROOT 同字号；Text 自身字体重写 NeiroTextActionStyle 的固定字号。
                                Text(NeiroLocalization.string("完成"))
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(NeiroTextActionStyle())
                        } else {
                            CacheEntryIconButton(label: NeiroLocalization.string("缓存")) {
                                toggleManaging()
                            }
                        }
                    }
                }
                .padding(.horizontal, 20)
                Divider()
            }
            // 管理栏是列表内的普通行，进入管理态时从顶部浮现。
            if isManagingActive {
                CacheManagementBar(
                    selectedCount: cacheSelection?.selectedCount ?? 0,
                    selectedBytesText: selectedBytesText,
                    isPinned: cacheSelection?.pinned ?? false,
                    isBusy: cachingBusy,
                    pinTitle: NeiroLocalization.string("锁定"),
                    startTitle: NeiroLocalization.string("缓存"),
                    onTogglePin: {
                        // 经 if-let 取得 Binding 再改，避免在可选链的临时值上调用 mutating 成员。
                        if let selection { selection.wrappedValue.pinned.toggle() }
                    },
                    onStart: {
                        guard let state = cacheSelection else { return }
                        let keys = state.selectedKeys()
                        let pinned = state.pinned
                        onStartCaching?(keys, pinned)
                        // 提交后清空已选集合，下次再进入管理态时无需手动逐个取消勾选。
                        if let selection { selection.wrappedValue.clear() }
                        // 提交后回到常态浏览，让行内进度直接可见；退出动画与列表显隐同一时长。
                        withAnimation(.easeInOut(duration: 0.18)) { isManaging = false }
                    }
                )
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
            }
            // 结果提示条紧随管理栏，位于文件列表之上。
            if let cacheStatusText, !cacheStatusText.isEmpty {
                CacheStatusBar(text: cacheStatusText) { onDismissCacheStatus?() }
                    .padding(.horizontal, 20)
            }
            if currentNodes.isEmpty {
                switch currentDirectoryLoadState {
                case .idle, .loading:
                    LoadingView(text: "加载目录…", fillsSpace: false)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 20)
                        .accessibilityIdentifier("file-directory-loading")
                case .failed(let message):
                    VStack(spacing: 10) {
                        Label(message, systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(NeiroTheme.dangerText)
                            .multilineTextAlignment(.center)
                            .accessibilityIdentifier("file-directory-error")
                        Button("重试") { onLoadFolder?(path) }
                            .buttonStyle(NeiroTextActionStyle())
                            .disabled(isSourceLoading)
                            .accessibilityIdentifier("file-directory-retry")
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                case .loaded:
                    InlineEmptyState(title: "此目录没有内容", systemImage: "folder")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .accessibilityIdentifier("file-directory-empty")
                }
            }
            ForEach(Array(currentNodes.enumerated()), id: \.offset) { index, node in
                FileRow(node: node,
                        isExternalSource: isExternalSource,
                        sourceMount: sourceMount,
                        onPlay: { onPlay?($0, path + [index]) },
                        onOpenFile: onOpenFile,
                        onEnterFolder: { enter(index) },
                        isManaging: isManagingActive,
                        isSelected: isNodeSelected(node),
                        onToggleSelection: {
                            toggleSelection(for: node)
                        },
                        allowsCacheSelection: node.isAudio || (node.isFolder && node.containsAudio),
                        cacheStatus: cacheStatus(for: node),
                        isListened: node.isAudio && (node.hash.map { listenedTrackHashes.contains($0) } ?? false))
            }
            .opacity(contentOpacity)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: DirectoryLoadRequest(path: path, state: currentDirectoryLoadState,
                                       isSourceLoading: isSourceLoading)) {
            guard !path.isEmpty, !isSourceLoading, currentDirectoryLoadState == .idle else { return }
            onLoadFolder?(path)
        }
        // 目录切换不改变外层滚动位置；内容缩短时由系统按可滚动范围钳制。
        // 视图消失时取消动画并恢复可见，避免取消后永久透明。
        .onDisappear {
            switchTask?.cancel()
            switchTask = nil
            contentOpacity = 1
        }
        .onChange(of: preferredPath) { _, _ in
            // 上层的偏好目录变了（例如偏好设置改变，或整棵树补齐后重算）。
            applyPreferredPathIfUserHasNotNavigated()
        }
        .onChange(of: nodes) { oldNodes, newNodes in
            switchTask?.cancel()
            switchTask = nil
            switchGeneration += 1
            path = TrackNode.rebasedDirectoryPath(path, from: oldNodes, in: newNodes)
            contentOpacity = 1
            // 懒加载来源补齐子目录后，偏好可能才第一次可解析；重定位之后再应用一次。
            applyPreferredPathIfUserHasNotNavigated()
        }
    }

    private struct DirectoryLoadRequest: Equatable {
        let path: [Int]
        let state: ExternalDirectoryLoadState
        let isSourceLoading: Bool
    }

    // MARK: - 面包屑

    private var breadcrumb: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    breadcrumbItem("ROOT", isCurrent: path.isEmpty, showsFolder: true,
                                   isRoot: true,
                                   accessibilityName: "根目录", action: popToRoot)
                        .id(0)
                        .accessibilityIdentifier("file-breadcrumb-root")

                    ForEach(Array(path.enumerated()), id: \.offset) { idx, _ in
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(NeiroTheme.textTertiary.opacity(0.65))
                            .accessibilityHidden(true)
                        if let folder = TrackNode.node(at: Array(path.prefix(idx + 1)), in: nodes) {
                            breadcrumbItem(folder.title, isCurrent: idx == path.count - 1,
                                           showsFolder: idx == path.count - 1,
                                           accessibilityName: folder.title) {
                                popTo(idx)
                            }
                            .id(idx + 1)
                        }
                    }
                }
            }
            // 仅滚动路径条，让新进入的目录可见；不改变外层文件列表的位置。
            .onAppear {
                if isExternalSource { proxy.scrollTo(path.count, anchor: .trailing) }
            }
            .onChange(of: path) { _, newPath in
                proxy.scrollTo(newPath.count, anchor: .trailing)
            }
        }
    }

    private func breadcrumbItem(
        _ title: String,
        isCurrent: Bool,
        showsFolder: Bool,
        isRoot: Bool = false,
        accessibilityName: String,
        action: @escaping () -> Void
    ) -> some View {
        let isHighlighted = isCurrent && !isRoot
        let currentFill = NeiroTheme.accentCrimson
        return Button(action: action) {
            HStack(spacing: 5) {
                if showsFolder {
                    Image(systemName: isCurrent && !isRoot ? "folder.fill" : "folder")
                        .foregroundStyle(isHighlighted ? .white : NeiroTheme.textSecondary)
                }
                Text(title)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .font(.caption.weight(isCurrent ? .semibold : .medium))
            .foregroundStyle(isHighlighted ? .white : NeiroTheme.textSecondary)
            .padding(.horizontal, isHighlighted ? 7 : 4)
            .padding(.vertical, isHighlighted ? 3 : 2)
            .background(isHighlighted ? currentFill : .clear,
                        in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .frame(minHeight: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityName)
        .accessibilityValue(isCurrent ? "当前目录" : "上级目录")
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }

    // MARK: - 导航

    /// 切换目录前取消旧动画，并通过代次校验防止快速导航后恢复过期状态。
    private func performPathChange(_ mutate: @escaping () -> Void) {
        switchTask?.cancel()
        switchGeneration += 1
        let gen = switchGeneration
        switchTask = Task { @MainActor in
            let reveal = Animation.easeOut(duration: 0.1)
            withAnimation(.easeIn(duration: 0.06)) {
                contentOpacity = 0.82
            }
            do {
                try await Task.sleep(nanoseconds: 60_000_000)
            } catch {
                if gen == switchGeneration {
                    withAnimation(reveal) {
                        contentOpacity = 1
                    }
                }
                return
            }
            guard gen == switchGeneration, !Task.isCancelled else { return }

            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                mutate()
                contentOpacity = 0.82
            }
            withAnimation(reveal) {
                contentOpacity = 1
            }
        }
    }

    /// 在用户未手动导航的前提下应用偏好目录；若偏好目录为空且当前不在根目录，则回退至根目录。
    private func applyPreferredPathIfUserHasNotNavigated() {
        guard !hasUserNavigated else { return }
        guard !preferredPath.isEmpty else {
            guard !path.isEmpty else { return }
            performPathChange { path = [] }
            return
        }
        guard let target = Self.directoryPath(preferredPath, in: nodes),
              target != path else { return }
        performPathChange { path = target }
    }

    private func enter(_ folderIndex: Int) {
        hasUserNavigated = true
        performPathChange { path.append(folderIndex) }
    }

    /// 返回根目录；已位于根目录时不重复切换内容。
    private func popToRoot() {
        guard !path.isEmpty else { return }
        hasUserNavigated = true
        performPathChange { path = [] }
    }

    /// 返回指定层级；点击当前层级或无效索引时保留原内容。
    private func popTo(_ index: Int) {
        guard index >= 0, index < path.count - 1 else { return }
        hasUserNavigated = true
        performPathChange { path = Array(path[0...index]) }
    }
}

/// 文件行与播放器共享来源身份；只有主站缺 hash 时沿用文件名匹配。
enum FilePlaybackIdentity {
    static func matches(_ node: TrackNode, current: AudioTrack?, sourceMount: SourceMountIdentity? = nil,
                        isExternalSource: Bool = false) -> Bool {
        guard node.isAudio, let current else { return false }
        if isExternalSource || sourceMount != nil || node.sourceTrackMount != nil {
            guard current.mediaRoute.isExternal,
                  let sourceMount, let currentMount = current.sourceMount,
                  sourceMount.identityKey == currentMount.identityKey,
                  let nodeKey = node.sourceTrackMount?.rawTrackKey, !nodeKey.isEmpty,
                  let currentKey = current.hash, !currentKey.isEmpty else { return false }
            return ExternalSourceIdentity.keyComponent(nodeKey) == ExternalSourceIdentity.keyComponent(currentKey)
        }
        guard !current.mediaRoute.isExternal else { return false }
        if let nodeHash = node.hash, !nodeHash.isEmpty, let currentHash = current.hash, !currentHash.isEmpty {
            return nodeHash == currentHash
        }
        return normalizedFilename(node.title) == normalizedFilename(current.title)
    }

    private static func normalizedFilename(_ filename: String) -> String {
        let base = (filename as NSString).deletingPathExtension
        return base.lowercased()
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: "-", with: "")
    }
}

// MARK: - 单行

/// 展示文件类型、元数据与当前音轨状态，并转发文件操作。
private struct FileRow: View {
    let node: TrackNode
    let isExternalSource: Bool
    let sourceMount: SourceMountIdentity?
    var onPlay: ((TrackNode) -> Void)?
    var onOpenFile: ((TrackNode) -> Void)?
    var onEnterFolder: (() -> Void)?
    /// 管理态点按改为切换选择，不触发播放、进目录或菜单。
    var isManaging = false
    var isSelected = false
    var onToggleSelection: (() -> Void)?
    /// 可勾选缓存：仅音频文件与递归含音频的文件夹，其余行不渲染勾选圈。
    var allowsCacheSelection = true
    /// 行尾缓存状态；nil 表示不展示（非音频行、进度未注入，或管理态下的未缓存行）。
    var cacheStatus: (fraction: Double?, isReady: Bool)?
    /// 是否已听完（播放进度达到 85% 或会话标记为 completed）。
    var isListened = false

    @Environment(\.colorScheme) private var colorScheme

    private let player = AudioPlayerService.shared

    private var isFolder: Bool { node.isFolder }

    private var isCurrent: Bool {
        FilePlaybackIdentity.matches(node, current: player.currentTrack, sourceMount: sourceMount,
                                     isExternalSource: isExternalSource)
    }

    var body: some View {
        activatedRow
            .accessibilityLabel(Text(node.title))
            .accessibilityIdentifier("file-node-\(node.id)")
            .accessibilityValue(Text(isCurrent ? (player.isPlaying ? "当前曲目，正在播放" : "当前曲目，已暂停") : ""))
    }

    /// 管理态在内容左侧固定 20pt 勾选槽；音频行整行切换勾选，其余行保持常态激活。
    @ViewBuilder
    private var activatedRow: some View {
        if isManaging {
            HStack(spacing: 10) {
                selectionSlot
                if node.isAudio {
                    rowContent
                        .contentShape(Rectangle())
                        .onTapGesture { onToggleSelection?() }
                        .accessibilityAddTraits(.isButton)
                        .accessibilityAction(.default) { onToggleSelection?() }
                } else {
                    rowContent
                        .neiroCompactContextMenu(onOpen: activate, appearance: .compactActions) {
                            NeiroMenuButton("复制文件名", systemImage: "doc.on.doc", centersLabel: true) {
                                ClipboardFeedback.copy(node.title, message: "已复制文件名")
                            }
                        } preview: {
                            NeiroMenuNamePreview(node.title)
                        }
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 6)
            .frame(minHeight: 52, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .sensoryFeedback(.selection, trigger: node.id)
        } else {
            rowContent
                .padding(.horizontal, 20)
                .padding(.vertical, 6)
                .frame(minHeight: 52, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .sensoryFeedback(.selection, trigger: node.id)
                .neiroCompactContextMenu(onOpen: activate, appearance: .compactActions) {
                    NeiroMenuButton("复制文件名", systemImage: "doc.on.doc", centersLabel: true) {
                        ClipboardFeedback.copy(node.title, message: "已复制文件名")
                    }
                } preview: {
                    NeiroMenuNamePreview(node.title)
                }
        }
    }

    /// 管理态前导槽：可勾选放勾选圈，不可勾选放等宽透明占位以保持图标列对齐。
    @ViewBuilder
    private var selectionSlot: some View {
        if allowsCacheSelection {
            CacheSelectionIndicator(isSelected: isSelected)
                // 文件夹行仅圈可切换选择，纵向扩到 40pt 命中区且不改变 52pt 行高。
                .frame(height: 40)
                .contentShape(Rectangle())
                .onTapGesture { onToggleSelection?() }
        } else {
            Color.clear
                .frame(width: CacheSelectionIndicator.size, height: CacheSelectionIndicator.size)
        }
    }

    /// 行内容：图标、标题与元数据；不含勾选槽与行内边距。
    private var rowContent: some View {
        HStack(spacing: 10) {
            Image(systemName: iconName)
                .font(.system(size: 18))
                .foregroundStyle(iconColor)
                .frame(width: 26)

            if isFolder {
                if isExternalSource, let modifiedAt = node.sourceModifiedAt {
                    VStack(alignment: .leading, spacing: 2) {
                        folderTitle
                        ExternalSourceModificationTime(date: modifiedAt)
                    }
                } else {
                    folderTitle
                }
                Spacer(minLength: 0)
                if let countText = folderCountText {
                    Text(countText)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(NeiroTheme.textSecondary)
                }
                Image(systemName: "chevron.right")
                    .font(.caption2)
                    .foregroundStyle(NeiroTheme.textTertiary)
                    .frame(width: 12)
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    Text(displayTitle)
                        .font(isCurrent ? .subheadline.weight(.semibold) : .subheadline)
                        .foregroundStyle(isCurrent ? NeiroTheme.accentText : NeiroTheme.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .neiroMenuSourceAnchor()
                    // 缓存状态紧随时长、音频类型、大小同处一行，以统一的间隔与分隔点无缝接入元信息流。
                    // 用户硬性要求：“已听完”微标记必须插入到缓存状态之前！
                    HStack(spacing: 6) {
                        Text(secondaryLine)
                            .font(.caption)
                            .foregroundStyle(NeiroTheme.textSecondary)
                            .lineLimit(1)
                            .layoutPriority(1)
                        if isListened {
                            HStack(spacing: 6) {
                                Text("·")
                                    .font(.system(size: 11))
                                    .foregroundStyle(NeiroTheme.textTertiary)
                                Text(NeiroLocalization.string("已听完"))
                                    .font(.system(size: 11))
                                    .foregroundStyle(NeiroTheme.textTertiary)
                            }
                            .fixedSize()
                        }
                        if let cacheStatus {
                            CacheInlineProgress(fraction: cacheStatus.fraction, isReady: cacheStatus.isReady)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if isCurrent {
                    if player.isPlaying {
                        NowPlayingWaveform(color: NeiroTheme.accentText)
                    } else {
                        Image(systemName: "pause.fill")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(NeiroTheme.accentText)
                            .frame(width: 22)
                    }
                }
            }
        }
    }

    private var folderTitle: some View {
        Text(node.title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(NeiroTheme.textPrimary)
            .lineLimit(1)
            .truncationMode(.tail)
            .neiroMenuSourceAnchor()
    }

    /// 文件夹右侧数字：管理态为递归可选音频轨数，浏览态保持直接子节点数。
    private var folderCountText: String? {
        guard let children = node.children, !children.isEmpty else { return nil }
        let count = isManaging ? selectableAudioCount : children.count
        return count > 0 ? "\(count)" : nil
    }

    /// 递归可选音频轨数；无 hash 的音轨不可缓存，不计入。
    private var selectableAudioCount: Int {
        node.flattenAudio().filter { !($0.hash ?? "").isEmpty }.count
    }

    private func activate() {
        if isFolder {
            onEnterFolder?()
        } else if node.isVideoFile {
            onOpenFile?(node)
        } else if node.isAudio {
            #if DEBUG
            print("[Neiro] tap audio: \(node.title) hash=\(node.hash ?? "?")")
            #endif
            onPlay?(node)
        } else {
            onOpenFile?(node)
        }
    }

    // MARK: - 显示标题与次级信息

    /// 已知扩展名集合：仅这些扩展名才隐藏主标题扩展名，避免误删含点的普通文件名。
    private static let knownExtensions: Set<String> = [
        "mp3", "m4a", "flac", "wav", "aac", "ogg", "opus", "wma",
        "mp4", "m4v", "mov", "webm", "mkv", "avi",
        "jpg", "jpeg", "png", "gif", "webp", "bmp",
        "lrc", "vtt", "srt",
        "txt", "pdf"
    ]

    /// 主标题循环剥离连续已知扩展名（TRACK1.wav.vtt → TRACK1），保留未知点号名称。
    /// 仅扩展名文件（.txt/.mp3）剥离后为空，回退原始文件名避免空标题。
    private var displayTitle: String {
        var name = node.title
        while true {
            let ext = (name as NSString).pathExtension.lowercased()
            guard !ext.isEmpty, Self.knownExtensions.contains(ext) else { break }
            name = (name as NSString).deletingPathExtension
        }
        return name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? node.title : name
    }

    private var secondaryLine: String {
        var parts: [String] = [typeLabel]
        if let s = node.size, s > 0 { parts.append(formatSize(s)) }
        if let d = node.duration, d > 0 { parts.append(formatDuration(d)) }
        return parts.joined(separator: " · ")
    }

    /// 优先按真实扩展名判定类型，避免 API 将 PDF 归为文本时显示为 TXT。
    private var typeLabel: String {
        let ext = node.fileExtension
        if !ext.isEmpty, Self.knownExtensions.contains(ext) {
            if ext == "jpg" || ext == "jpeg" { return "JPEG" }
            return ext.uppercased()
        }
        if node.isAudio { return "音频" }
        if node.isVideoFile { return "视频" }
        if node.isImageFile { return "图片" }
        if node.isSubtitleFile { return "字幕" }
        if node.isTextFile { return "文本" }
        return "文件"
    }

    private func formatSize(_ bytes: Int) -> String {
        let f = Double(bytes)
        if f > 1_000_000 { return String(format: "%.1f MB", f / 1_000_000) }
        if f > 1_000 { return String(format: "%.1f KB", f / 1_000) }
        return "\(bytes) B"
    }

    private func formatDuration(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%d:%02d", m, s)
    }

    // MARK: - 图标

    private var iconName: String {
        if isFolder { return "folder" }
        if node.isVideoFile { return "film" }
        if node.isImageFile { return "photo" }
        if node.isSubtitleFile { return "captions.bubble" }
        if node.fileExtension == "pdf" { return "doc.richtext" }
        if node.isTextFile { return "doc.text" }
        if node.isAudio { return "music.note" }
        return "doc"
    }

    private var iconColor: Color {
        let dark = colorScheme == .dark
        if isFolder { return dark ? Color(red: 209/255, green: 97/255, blue: 97/255) : Color(red: 190/255, green: 64/255, blue: 65/255) }
        if node.isVideoFile { return dark ? Color(red: 212/255, green: 129/255, blue: 73/255) : Color(red: 178/255, green: 93/255, blue: 37/255) }
        if node.isImageFile { return dark ? Color(red: 167/255, green: 106/255, blue: 182/255) : Color(red: 138/255, green: 82/255, blue: 153/255) }
        if node.isSubtitleFile { return dark ? Color(red: 233/255, green: 198/255, blue: 73/255) : Color(red: 232/255, green: 184/255, blue: 50/255) }
        if node.fileExtension == "pdf" { return dark ? Color(red: 140/255, green: 104/255, blue: 166/255) : Color(red: 87/255, green: 66/255, blue: 102/255) }
        if node.isTextFile { return dark ? Color(red: 146/255, green: 171/255, blue: 124/255) : Color(red: 120/255, green: 146/255, blue: 98/255) }
        if node.isAudio { return dark ? Color(red: 224/255, green: 122/255, blue: 122/255) : Color(red: 199/255, green: 85/255, blue: 85/255) }
        return NeiroTheme.textSecondary
    }
}
