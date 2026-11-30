import SwiftUI

/// 离线缓存展柜：按 `CachedWorkMetadataStore` 快照列出已缓存作品，含仅部分完成的进行中作品。
///
/// 快照类为 `@MainActor @Observable` 单例且未注入环境，正文直读 `allSnapshots()` 触发刷新；
/// 用户保留标记不在快照内，行内锁定指示取自后台读取的磁盘清单。
struct CachedWorksView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.audioDiskCache) private var audioDiskCache
    @Environment(\.audioPrefetchCoordinator) private var prefetchCoordinator
    @Environment(\.audioCacheProgressStore) private var progressStore
    @Environment(\.audioCacheMaintenance) private var audioCacheMaintenance
    @Environment(\.asmrAPI) private var api

    @State private var selectedWorkID: Int?
    @State private var openSwipeID: Int?
    @State private var isManaging = false
    @State private var selection: Set<Int> = []
    @State private var retainedWorkIDs: Set<Int> = []
    /// 磁盘对账结果：已完整缓存的轨数与该作品实际占用字节，避免用远端文件大小冒充占用。
    @State private var readyTrackCounts: [Int: Int] = [:]
    @State private var retainedTrackCounts: [Int: Int] = [:]
    @State private var cachedBytesByWork: [Int: Int64] = [:]
    @State private var isDeleting = false
    @State private var pendingWorkIDs: [Int] = []
    @State private var showDeleteConfirmation = false
    @State private var errorMessage: String?

    @State private var isCheckingIntegrity = false
    @State private var isHealingIntegrity = false
    @State private var integrityReport: CacheIntegrityReport? = nil

    private var store: CachedWorkMetadataStore { CachedWorkMetadataStore.shared }
    private var snapshots: [CachedWorkMetadataSnapshot] { store.allSnapshots() }
    private var workIDs: [Int] { snapshots.map(\.workID) }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                if isManaging { managementControls }
                if !snapshots.isEmpty && !isManaging {
                    cacheIntegrityCard
                }
                if let cachingSummaryText {
                    Text(cachingSummaryText)
                        .font(.caption)
                        .foregroundStyle(NeiroTheme.textSecondary)
                        .monospacedDigit()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("cachedWorks.caching-summary")
                }
                if let errorMessage {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(NeiroTheme.dangerText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if snapshots.isEmpty && !isManaging {
                    InlineEmptyState(title: "暂无相关作品缓存", systemImage: "cube.box")
                } else {
                    ForEach(snapshots) { snapshot in workRow(snapshot) }
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, TransparentHeaderStyle.secondary.slotHeight + 12)
            .miniPlayerContentPadding()
        }
        .background(NeiroTheme.background, ignoresSafeAreaEdges: .bottom)
        .transparentHeader(.secondary, NeiroLocalization.string("离线缓存"), onBack: { dismiss() }) {
            CacheEntryButton(title: isManaging
                             ? NeiroLocalization.string("完成")
                             : NeiroLocalization.string("管理"),
                             isActive: isManaging) {
                openSwipeID = nil
                isManaging.toggle()
                if !isManaging { selection.removeAll() }
            }
            .disabled(snapshots.isEmpty)
            .accessibilityIdentifier("cachedWorks.manage")
        }
        .navigationDestination(item: $selectedWorkID) { workID in
            CachedWorkDetailView(workID: workID)
        }
        .floatingConfirmation(NeiroLocalization.string("移除"), isPresented: $showDeleteConfirmation,
                              message: removalMessage,
                              confirmTitle: NeiroLocalization.string("删除"), onConfirm: {
            let targets = pendingWorkIDs
            pendingWorkIDs = []
            deleteWorks(targets)
        })
        .task(id: workIDs) { await reconcileWithDisk() }
        .onChange(of: workIDs) { _, ids in
            selection.formIntersection(ids)
            retainedWorkIDs.formIntersection(ids)
            readyTrackCounts = readyTrackCounts.filter { ids.contains($0.key) }
            cachedBytesByWork = cachedBytesByWork.filter { ids.contains($0.key) }
            if ids.isEmpty { isManaging = false }
            if let openSwipeID, !ids.contains(openSwipeID) { self.openSwipeID = nil }
            // 下钻作品已从快照库移除（末轨删除或对账修剪）：收起下钻页，展柜自身留在栈内。
            if let selectedWorkID, !ids.contains(selectedWorkID) { self.selectedWorkID = nil }
        }
    }

    // MARK: - 顶部管理栏

    private var managementControls: some View {
        HStack(spacing: 8) {
            Text(selectedCountText)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(NeiroTheme.textPrimary)
                .accessibilityIdentifier("cachedWorks.selected-count")
            Spacer(minLength: 8)
            Button(selection.count == snapshots.count
                   ? NeiroLocalization.string("取消全选")
                   : NeiroLocalization.string("全选")) {
                if selection.count == snapshots.count { selection.removeAll() }
                else { selection = Set(workIDs) }
            }
            .buttonStyle(SubtitleCompactActionStyle(font: .caption.weight(.semibold)))
            .disabled(snapshots.isEmpty || isDeleting)
            Button(NeiroLocalization.string("删除")) { prepareRemoval(Array(selection)) }
                .buttonStyle(SubtitleCompactActionStyle(font: .caption.weight(.semibold)))
                .disabled(selection.isEmpty || isDeleting)
                .accessibilityIdentifier("cachedWorks.delete-selected")
        }
    }

    /// 已选条数文案；格式串取自 `"已选 %lld 项"`，由 `String(format:)` 填数。
    private var selectedCountText: String {
        String(format: NeiroLocalization.string("已选 %lld 项"), Int64(selection.count))
    }

    // MARK: - 顶部合计

    /// 至少一条音轨未完成的作品计入进行中；无进行中任务时返回 nil，整行不渲染。
    private var cachingSummaryText: String? {
        let activeCount = snapshots.filter { snapshot in
            snapshot.tracks.values.contains { !$0.isComplete }
        }.count
        guard activeCount > 0 else { return nil }
        return String(format: NeiroLocalization.string("正在缓存 %lld 项 · 已完成 %lld 项"),
                      Int64(activeCount), Int64(snapshots.count - activeCount))
    }

    // MARK: - 列表行

    /// 数据行表达三种状态：全部完整、部分完成、进行中（尚无完整轨）；轨数与体积取对账后的实际值。
    private func detailText(for snapshot: CachedWorkMetadataSnapshot) -> String {
        let readyCount = readyTrackCounts[snapshot.workID] ?? Self.completeTrackCount(of: snapshot)
        let unfinishedCount = Self.unfinishedTrackCount(of: snapshot)
        let bytes = cachedBytesByWork[snapshot.workID] ?? Self.remoteTotalBytes(of: snapshot)
        var parts: [String] = []
        if unfinishedCount > 0 {
            parts.append(String(format: NeiroLocalization.string("%lld 轨 • 已缓存 · %lld 轨 • 未完成"),
                                Int64(readyCount), Int64(unfinishedCount)))
        } else {
            parts.append(String(format: NeiroLocalization.string("%lld 轨 • 已缓存"), Int64(readyCount)))
        }
        if bytes > 0 { parts.append(ByteFormatter.humanReadable(bytes)) }
        return parts.joined(separator: " · ")
    }

    /// 快照内已完整缓存的轨数；对账未完成时作为已缓存轨数的回落值。
    private static func completeTrackCount(of snapshot: CachedWorkMetadataSnapshot) -> Int {
        snapshot.tracks.values.filter { $0.isComplete }.count
    }

    /// 快照内记录为未完成的轨数：展柜据此与已完成作品混排。
    private static func unfinishedTrackCount(of snapshot: CachedWorkMetadataSnapshot) -> Int {
        snapshot.tracks.values.filter { !$0.isComplete }.count
    }

    /// 未对账前的回落值：已完整音轨的远端文件大小之和；未完成音轨的实际占用未知，不计入。
    private static func remoteTotalBytes(of snapshot: CachedWorkMetadataSnapshot) -> Int64 {
        snapshot.tracks.values.reduce(Int64(0)) { partial, track in
            guard track.isComplete else { return partial }
            let (sum, overflow) = partial.addingReportingOverflow(track.size ?? 0)
            return overflow ? Int64.max : sum
        }
    }

    /// 作品级锁定状态：全锁、部分锁、未锁。
    enum WorkRetentionState: Equatable {
        case all
        case partial
        case none
    }

    private func retentionState(for snapshot: CachedWorkMetadataSnapshot) -> WorkRetentionState {
        let ready = readyTrackCounts[snapshot.workID] ?? Self.completeTrackCount(of: snapshot)
        let retained = retainedTrackCounts[snapshot.workID] ?? 0
        guard ready > 0, retained > 0 else { return .none }
        return retained >= ready ? .all : .partial
    }

    /// 作品级批量锁定取反：当前为全锁时一键全解锁；部分锁或未锁时一键全锁定。
    private func toggleWorkLock(for snapshot: CachedWorkMetadataSnapshot) {
        guard let cache = audioDiskCache, !isDeleting else { return }
        let current = retentionState(for: snapshot)
        let targetRetained = (current != .all)
        Task {
            await Task.detached(priority: .utility) {
                for hash in snapshot.tracks.keys {
                    guard let key = AudioCacheKey(workId: snapshot.workID, hash: hash) else { continue }
                    try? cache.setUserRetained(key, retained: targetRetained)
                }
            }.value
            await reconcileWithDisk()
        }
    }

    // MARK: - 离线缓存完整性检查与损坏修复

    private var cacheIntegrityCard: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(NeiroLocalization.string("离线缓存完整性"))
                    .font(.body.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textPrimary)

                Text(integrityDetailText)
                    .font(.caption2)
                    .foregroundStyle(NeiroTheme.textTertiary)
                    .lineLimit(1)
            }

            Spacer()

            integrityActionButton
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .neiroCardSurface(cornerRadius: 12)
    }

    private var integrityDetailText: String {
        if isCheckingIntegrity {
            return NeiroLocalization.string("正在校验…")
        }
        if isHealingIntegrity {
            return NeiroLocalization.string("正在补全…")
        }
        if let report = integrityReport {
            if report.corruptedCount > 0 {
                return String(format: NeiroLocalization.string("%d 轨待修复"), report.corruptedCount)
            } else {
                return String(format: NeiroLocalization.string("%d 轨完整"), report.totalChecked)
            }
        }
        return NeiroLocalization.string("未校验")
    }

    private var integrityActionButton: some View {
        let hasCorrupted = (integrityReport?.corruptedCount ?? 0) > 0
        let buttonTitle = hasCorrupted
            ? NeiroLocalization.string("重新补全")
            : NeiroLocalization.string("检查完整性")

        return Button {
            if hasCorrupted {
                performHealIntegrity()
            } else {
                performCheckIntegrity()
            }
        } label: {
            HStack(spacing: 4) {
                if isCheckingIntegrity || isHealingIntegrity {
                    ProgressView()
                        .tint(.white)
                        .scaleEffect(0.8)
                }
                Text(buttonTitle)
                    .font(.caption.weight(.semibold))
            }
            .foregroundStyle(Color.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(
                NeiroTheme.accentCrimson,
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
        }
        .buttonStyle(.plain)
        .disabled(isCheckingIntegrity || isHealingIntegrity || isDeleting)
    }

    private func performCheckIntegrity() {
        guard !isCheckingIntegrity, !isHealingIntegrity else { return }
        isCheckingIntegrity = true
        Task {
            do {
                let targetWorkIDs = Set(snapshots.map(\.workID))
                let report = try await audioCacheMaintenance?.checkCacheIntegrity(forWorkIDs: targetWorkIDs)
                self.integrityReport = report
                self.isCheckingIntegrity = false
            } catch {
                self.isCheckingIntegrity = false
            }
        }
    }

    private func performHealIntegrity() {
        guard !isHealingIntegrity, let report = integrityReport, !report.corruptedKeys.isEmpty else { return }
        isHealingIntegrity = true
        Task {
            _ = await audioCacheMaintenance?.healMissingFragments(for: report.corruptedKeys, api: api)
            let targetWorkIDs = Set(snapshots.map(\.workID))
            let refreshedReport = try? await audioCacheMaintenance?.checkCacheIntegrity(forWorkIDs: targetWorkIDs)
            self.integrityReport = refreshedReport
            self.isHealingIntegrity = false
        }
    }

    private func workRow(_ snapshot: CachedWorkMetadataSnapshot) -> some View {
        SubtitleSwipeDeleteRow(id: String(snapshot.workID),
                               openID: swipeBinding,
                               enabled: !isManaging && !isDeleting,
                               accessibilityLabel: NeiroLocalization.string("删除"),
                               onDelete: { prepareRemoval([snapshot.workID]) }) {
            CachedWorkRow(snapshot: snapshot,
                          detailText: detailText(for: snapshot),
                          isSelected: selection.contains(snapshot.workID),
                          isManaging: isManaging,
                          retentionState: retentionState(for: snapshot),
                          onTap: { handleTap(snapshot) },
                          onToggleLock: { toggleWorkLock(for: snapshot) })
        }
        .disabled(isDeleting)
    }

    private var swipeBinding: Binding<String?> {
        Binding(get: { openSwipeID.map { String($0) } },
                set: { openSwipeID = $0.flatMap { Int($0) } })
    }

    private func handleTap(_ snapshot: CachedWorkMetadataSnapshot) {
        guard !isDeleting else { return }
        if isManaging {
            if selection.contains(snapshot.workID) { selection.remove(snapshot.workID) }
            else { selection.insert(snapshot.workID) }
        } else {
            selectedWorkID = snapshot.workID
        }
    }

    // MARK: - 磁盘对账

    /// 对账结果：保留标记、实际已完整缓存的轨数、实际占用字节，以及磁盘上已消失的已完整音轨。
    private struct DiskReconciliation {
        var retainedWorkIDs: Set<Int> = []
        var retainedTrackCounts: [Int: Int] = [:]
        var readyTrackCounts: [Int: Int] = [:]
        var cachedBytesByWork: [Int: Int64] = [:]
        var vanishedHashesByWork: [Int: [String]] = [:]
        /// 已完整缓存的单轨标识（`AudioCacheKey.stableIdentifier`），供跨页进度源发布。
        var readyIdentifiers: Set<String> = []
    }

    /// 按磁盘清单对账：刷新保留标记与真实占用，修剪磁盘上已不存在且已完整缓存的音轨。
    /// 未完成音轨即便清单缺失也保留，用户仍需入口继续缓存；修剪写入后 `workIDs` 变化会再触发一次，收敛即停。
    private func reconcileWithDisk() async {
        let targets = snapshots
        guard !targets.isEmpty, let cache = audioDiskCache else {
            retainedWorkIDs = []
            retainedTrackCounts = [:]
            readyTrackCounts = [:]
            cachedBytesByWork = [:]
            return
        }
        let result = await Task.detached(priority: .utility) { () -> DiskReconciliation in
            var out = DiskReconciliation()
            for snapshot in targets {
                if Task.isCancelled { return out }
                var ready = 0
                var retained = 0
                var bytes: Int64 = 0
                var vanished: [String] = []
                for (hash, track) in snapshot.tracks {
                    guard let key = AudioCacheKey(workId: snapshot.workID, hash: hash) else { continue }
                    guard let manifest = try? cache.manifest(for: key) else {
                        // 清单已不存在：已完整条目的字节已被淘汰或删除，记录元数据属幽灵条目。
                        if track.isComplete { vanished.append(hash) }
                        continue
                    }
                    if manifest.isFullyCached {
                        ready += 1
                        out.readyIdentifiers.insert(key.stableIdentifier)
                    }
                    let (sum, overflow) = bytes.addingReportingOverflow(manifest.cachedBytes)
                    bytes = overflow ? Int64.max : sum
                    if manifest.isUserRetained {
                        retained += 1
                        out.retainedWorkIDs.insert(snapshot.workID)
                    }
                }
                out.readyTrackCounts[snapshot.workID] = ready
                out.retainedTrackCounts[snapshot.workID] = retained
                out.cachedBytesByWork[snapshot.workID] = bytes
                if !vanished.isEmpty { out.vanishedHashesByWork[snapshot.workID] = vanished }
            }
            return out
        }.value
        guard !Task.isCancelled else { return }
        retainedWorkIDs = result.retainedWorkIDs
        retainedTrackCounts = result.retainedTrackCounts
        readyTrackCounts = result.readyTrackCounts
        cachedBytesByWork = result.cachedBytesByWork
        // 同一次磁盘扫描顺带发布跨页进度源；发布源缺失时只跳过发布，保留本地对账结果。
        if let progressStore = progressStore {
            // 范围取本次对账覆盖的作品，范围外作品的就绪标记不被本次发布改写。
            progressStore.publish(ready: result.readyIdentifiers,
                                  active: progressStore.activeWorkIDs,
                                  scopedWorkIDs: Set(targets.map(\.workID)))
        }
        for (workID, hashes) in result.vanishedHashesByWork {
            store.removeTracks(workID: workID, hashes: hashes)
        }
    }

    // MARK: - 删除

    private var removalMessage: String {
        switch pendingWorkIDs.count {
        case 0:
            return ""
        case 1:
            let title = store.snapshot(for: pendingWorkIDs[0])?.title ?? ""
            return String(format: NeiroLocalization.string("移除作品 %@"), title)
        default:
            return selectedCountText
        }
    }

    private func prepareRemoval(_ targets: [Int]) {
        let existing = targets.filter { store.snapshot(for: $0) != nil }
        guard !existing.isEmpty, !isDeleting else { return }
        openSwipeID = nil
        pendingWorkIDs = existing
        showDeleteConfirmation = true
    }

    /// 先删缓存文件再删快照：清缓存失败时保留条目，避免留下无文件可播放的幽灵行。
    /// 必须用共享实例：自建实例与播放链路各持独立锁，会与同一目录的读写产生竞态。
    private func deleteWorks(_ targets: [Int]) {
        guard !targets.isEmpty, !isDeleting, let cache = audioDiskCache else { return }
        isDeleting = true
        let coordinator = prefetchCoordinator
        Task {
            defer { isDeleting = false }
            // 先停该作品的在途预取，避免删除后仍有块写入。
            for workID in targets { await coordinator?.cancel(workID: workID) }
            let removed: [Int]
            do {
                removed = try await Task.detached(priority: .utility) {
                    var cleared: [Int] = []
                    for workID in targets {
                        if Task.isCancelled { throw CancellationError() }
                        _ = try cache.clearWork(workId: workID)
                        cleared.append(workID)
                    }
                    return cleared
                }.value
            } catch {
                errorMessage = NetworkErrorText.message(for: error, fallback: "本地文件操作失败，请重试")
                return
            }
            for workID in removed { store.removeWork(workID: workID) }
            selection.subtract(removed)
            errorMessage = nil
        }
    }
}

// MARK: - 展柜行

/// 单部已缓存作品行：48pt 方形封面 + 标题 + 紧凑数据行（轨道数 / 轨道跨度 / 占用体积）。
private struct CachedWorkRow: View {
    let snapshot: CachedWorkMetadataSnapshot
    /// 已由上层按磁盘对账结果生成的紧凑数据行。
    let detailText: String
    let isSelected: Bool
    let isManaging: Bool
    let retentionState: CachedWorksView.WorkRetentionState
    let onTap: () -> Void
    let onToggleLock: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            if isManaging { CacheSelectionIndicator(isSelected: isSelected) }
            Button(action: onTap) {
                HStack(spacing: 12) {
                    RemoteImage(url: URL(string: snapshot.coverURLString),
                                contentMode: .fill,
                                targetPointSize: CGSize(width: 48, height: 48))
                        .frame(width: 48, height: 48)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(snapshot.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(NeiroTheme.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Text(detailText)
                            .font(.caption)
                            .foregroundStyle(NeiroTheme.textSecondary)
                            .lineLimit(1)
                            .monospacedDigit()
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if !isManaging {
                Button(action: onToggleLock) {
                    Group {
                        switch retentionState {
                        case .all:
                            Image(systemName: "lock.fill")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(NeiroTheme.accentCrimson)
                        case .partial:
                            Image(systemName: "lock")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(NeiroTheme.accentCrimson)
                        case .none:
                            Image(systemName: "lock")
                                .font(.system(size: 15, weight: .regular))
                                .foregroundStyle(NeiroTheme.textTertiary)
                        }
                    }
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(NeiroLocalization.string("锁定"))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .neiroCardSurface(cornerRadius: 14)
        .accessibilityLabel(snapshot.title)
        .accessibilityValue(detailText)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("cachedWorks.row.\(snapshot.workID)")
    }
}

// MARK: - 行内选择标记

/// 行内勾选圈直接复用 `DesignSystem/Components/CacheSelectionControls.swift` 的共享实现。
