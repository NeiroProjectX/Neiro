import SwiftUI

/// 离线缓存展柜：
/// 默认收起全部作品卡、无展开箭头，轻点卡片按「收听统计」同款圆点连线就地展开音轨；
/// 支持外层整部 / 内层单轨双层左滑删除，以及管理态多选作品与展开单轨勾选。
struct CachedWorksView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.audioDiskCache) private var audioDiskCache
    @Environment(\.audioPrefetchCoordinator) private var prefetchCoordinator
    @Environment(\.audioCacheProgressStore) private var progressStore
    @Environment(\.audioCacheMaintenance) private var audioCacheMaintenance
    @Environment(\.asmrAPI) private var api

    @State private var expandedWorkIDs: Set<Int> = []
    @State private var swipeTarget: CachedSwipeTarget?
    @State private var isManaging = false
    @State private var trackSelection = CachedTrackSelectionState()

    /// 磁盘对账结果：就绪轨集合、保留标记、作品/音轨实际缓存字节。
    @State private var readyHashesByWork: [Int: Set<String>] = [:]
    @State private var retainedHashesByWork: [Int: Set<String>] = [:]
    @State private var cachedBytesByWork: [Int: Int64] = [:]
    @State private var cachedBytesByHash: [String: Int64] = [:]

    @State private var isDeleting = false
    @State private var pendingDeletion: PendingDeletion?
    @State private var showDeleteConfirmation = false
    @State private var errorMessage: String?

    @State private var isCheckingIntegrity = false
    @State private var isHealingIntegrity = false
    @State private var integrityReport: CacheIntegrityReport?
    @State private var mutationGeneration: UInt64 = 0

    private enum PendingDeletion: Equatable {
        case works([Int])
        case tracks([CachedTrackTarget])
    }

    struct CachedTrackTarget: Equatable, Hashable {
        let workID: Int
        let hash: String
    }

    private var store: CachedWorkMetadataStore { CachedWorkMetadataStore.shared }
    private var snapshots: [CachedWorkMetadataSnapshot] { store.allSnapshots() }
    private var workIDs: [Int] { snapshots.map(\.workID) }
    private var allOrderedHashesKey: [String] {
        snapshots.flatMap { Self.sortedTracks(of: $0).map(\.hash) }
    }
    private var activeWorkIDsKey: [Int] {
        Array((progressStore?.activeWorkIDs ?? []).sorted())
    }

    private var totalTracksCount: Int {
        snapshots.reduce(0) { $0 + $1.tracks.count }
    }

    private var totalCachedBytes: Int64 {
        snapshots.reduce(Int64(0)) { partial, snapshot in
            let workBytes = effectiveBytes(for: snapshot)
            let (sum, overflow) = partial.addingReportingOverflow(workBytes)
            return overflow ? Int64.max : sum
        }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                if isManaging {
                    managementControls
                } else if !snapshots.isEmpty {
                    summaryStrip
                }

                if let errorMessage {
                    CacheStatusBar(text: errorMessage, isError: true) {
                        withAnimation(.easeInOut(duration: 0.18)) { self.errorMessage = nil }
                    }
                }

                if snapshots.isEmpty && !isManaging {
                    EmptyStateView(
                        title: "暂无离线缓存",
                        systemImage: "cube.box",
                        message: "下载音轨后即可离线收听"
                    )
                    .frame(minHeight: 360)
                } else {
                    ForEach(snapshots) { snapshot in
                        workCard(snapshot)
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, TransparentHeaderStyle.secondary.slotHeight + 12)
            .miniPlayerContentPadding()
        }
        .scrollIndicators(.hidden)
        .neiroSoftTopOverscroll()
        .background(NeiroTheme.background, ignoresSafeAreaEdges: .bottom)
        .transparentHeader(.secondary, NeiroLocalization.string("离线缓存"), onBack: { dismiss() }) {
            TransparentHeaderManageButton(isManaging: isManaging) {
                withAnimation(.easeInOut(duration: 0.18)) {
                    swipeTarget = nil
                    isManaging.toggle()
                    if !isManaging { trackSelection.clear() }
                }
            }
            .disabled(snapshots.isEmpty || isCheckingIntegrity || isHealingIntegrity)
            .accessibilityIdentifier("cachedWorks.manage")
        }
        .floatingConfirmation(
            NeiroLocalization.string("移除"),
            isPresented: $showDeleteConfirmation,
            message: removalMessage,
            confirmTitle: NeiroLocalization.string("删除"),
            onConfirm: {
                guard let pending = pendingDeletion else { return }
                pendingDeletion = nil
                executeDeletion(pending)
            }
        )
        .task(id: allOrderedHashesKey) { await reconcileWithDisk() }
        .onChange(of: activeWorkIDsKey) { oldActive, newActive in
            if oldActive != newActive {
                Task { await reconcileWithDisk() }
            }
        }
        .onChange(of: snapshots) { oldSnapshots, current in
            let validWorkIDs = Set(current.map(\.workID))
            let validHashes = Set(current.flatMap { $0.tracks.keys })
            // 作品或音轨集合缩减时作废旧校验报告，防止补全按钮触发已删除条目的重下。
            let oldHashes = Set(oldSnapshots.flatMap { $0.tracks.keys })
            if !oldHashes.isSubset(of: validHashes) {
                mutationGeneration &+= 1
                integrityReport = nil
            }
            expandedWorkIDs.formIntersection(validWorkIDs)
            trackSelection.prune(validHashes: validHashes)
            readyHashesByWork = readyHashesByWork.filter { validWorkIDs.contains($0.key) }
            retainedHashesByWork = retainedHashesByWork.filter { validWorkIDs.contains($0.key) }
            cachedBytesByWork = cachedBytesByWork.filter { validWorkIDs.contains($0.key) }
            cachedBytesByHash = cachedBytesByHash.filter { validHashes.contains($0.key) }
            if current.isEmpty { isManaging = false }
            if let swipeTarget {
                switch swipeTarget {
                case .work(let wid):
                    if !validWorkIDs.contains(wid) { self.swipeTarget = nil }
                case .track(let wid, let hash):
                    if !validHashes.contains(hash) || !expandedWorkIDs.contains(wid) {
                        self.swipeTarget = nil
                    }
                }
            }
        }
    }

    // MARK: - 顶部汇总与校验（防闪烁平滑反馈）

    private var summaryStrip: some View {
        let hasCorrupted = (integrityReport?.corruptedCount ?? 0) > 0
        let summaryParts: [String] = {
            var list = [
                String(format: NeiroLocalization.string("%lld 部作品"), Int64(snapshots.count)),
                String(format: NeiroLocalization.string("%lld 轨"), Int64(totalTracksCount))
            ]
            if totalCachedBytes > 0 {
                list.append(ByteFormatter.humanReadable(totalCachedBytes))
            }
            return list
        }()

        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(summaryParts.joined(separator: " · "))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textPrimary)
                    .monospacedDigit()
                    .lineLimit(1)

                Text(integrityDetailText)
                    .font(.caption2)
                    .foregroundStyle(integrityDetailColor)
                    .monospacedDigit()
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                if hasCorrupted {
                    performHealIntegrity()
                } else {
                    performCheckIntegrity()
                }
            } label: {
                Group {
                    if isCheckingIntegrity || isHealingIntegrity {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Text(hasCorrupted
                             ? NeiroLocalization.string("补全")
                             : NeiroLocalization.string("校验"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(hasCorrupted ? NeiroTheme.accentText : NeiroTheme.textPrimary)
                    }
                }
                .frame(minWidth: 56, minHeight: 28)
                .padding(.horizontal, 10)
                .background(
                    NeiroTheme.surface,
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(hasCorrupted ? NeiroTheme.accentText.opacity(0.6) : NeiroTheme.hairline,
                                      lineWidth: 0.7)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isCheckingIntegrity || isHealingIntegrity || isDeleting)
            .accessibilityIdentifier("cachedWorks.verify")
        }
        .padding(.horizontal, 2)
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
                return String(format: NeiroLocalization.string("发现 %d 轨损坏或残缺"), report.corruptedCount)
            }
            return "✓ " + String(format: NeiroLocalization.string("已校验 %d 轨，全部完整"), report.totalChecked)
        }
        return NeiroLocalization.string("未校验")
    }

    private var integrityDetailColor: Color {
        if isCheckingIntegrity || isHealingIntegrity {
            return NeiroTheme.textTertiary
        }
        if let report = integrityReport {
            return report.corruptedCount > 0 ? NeiroTheme.accentText : NeiroTheme.successText
        }
        return NeiroTheme.textTertiary
    }

    private func performCheckIntegrity() {
        guard !isCheckingIntegrity, !isHealingIntegrity else { return }
        isCheckingIntegrity = true
        let targetWorkIDs = Set(workIDs)
        let startGeneration = mutationGeneration
        Task {
            let startedAt = ContinuousClock.now
            let report: CacheIntegrityReport?
            var checkFailed = false
            do {
                report = try await audioCacheMaintenance?.checkCacheIntegrity(forWorkIDs: targetWorkIDs)
            } catch {
                report = nil
                checkFailed = true
            }
            // 最短保持 ~480ms 转圈过渡，避免本地清单瞬间返回造成按钮闪烁跳变。
            let elapsed = startedAt.duration(to: .now)
            let minimum = Duration.milliseconds(480)
            if elapsed < minimum {
                try? await Task.sleep(for: minimum - elapsed)
            }
            if mutationGeneration == startGeneration {
                self.integrityReport = report
            }
            if checkFailed {
                self.errorMessage = NeiroLocalization.string("本地文件操作失败，请重试")
            }
            self.isCheckingIntegrity = false
        }
    }

    private func performHealIntegrity() {
        guard !isHealingIntegrity, let report = integrityReport else { return }
        let validHashes = Set(snapshots.flatMap { $0.tracks.keys })
        let validKeys = report.corruptedKeys.filter { validHashes.contains($0.hash) }
        guard !validKeys.isEmpty else {
            integrityReport = nil
            return
        }
        isHealingIntegrity = true
        let targetWorkIDs = Set(workIDs)
        let startGeneration = mutationGeneration
        Task {
            _ = await audioCacheMaintenance?.healMissingFragments(for: validKeys, api: api)
            let refreshedReport = try? await audioCacheMaintenance?.checkCacheIntegrity(forWorkIDs: targetWorkIDs)
            if mutationGeneration == startGeneration {
                self.integrityReport = refreshedReport
            }
            self.isHealingIntegrity = false
            await reconcileWithDisk()
        }
    }

    // MARK: - 顶部管理栏

    private var allSnapshotHashes: [String] {
        snapshots.flatMap { $0.tracks.keys }
    }

    private var managementControls: some View {
        let allSelected = !allSnapshotHashes.isEmpty
            && allSnapshotHashes.allSatisfy { trackSelection.isSelected(hash: $0) }
        return HStack(spacing: 8) {
            Text(String(format: NeiroLocalization.string("已选 %lld 轨"), Int64(trackSelection.selectedCount)))
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(NeiroTheme.textPrimary)
                .monospacedDigit()
                .accessibilityIdentifier("cachedWorks.selected-count")
            Spacer(minLength: 8)
            Button(allSelected
                   ? NeiroLocalization.string("取消全选")
                   : NeiroLocalization.string("全选")) {
                trackSelection.toggleSelectAll(snapshots: snapshots)
            }
            .buttonStyle(SubtitleCompactActionStyle(font: .caption.weight(.semibold)))
            .disabled(snapshots.isEmpty || isDeleting)
            Button(NeiroLocalization.string("删除")) {
                prepareSelectedTracksRemoval()
            }
            .buttonStyle(SubtitleCompactActionStyle(font: .caption.weight(.semibold)))
            .disabled(trackSelection.isEmpty || isDeleting)
            .accessibilityIdentifier("cachedWorks.delete-selected")
        }
    }

    // MARK: - 作品卡片列表

    private func workCard(_ snapshot: CachedWorkMetadataSnapshot) -> some View {
        let tracks = Self.sortedTracks(of: snapshot)
        let isExpanded = expandedWorkIDs.contains(snapshot.workID)
        let isWorkActive = progressStore?.isActive(workID: snapshot.workID) ?? false
        let liveFraction = averageLiveFraction(for: snapshot, tracks: tracks)

        return CachedWorkCard(
            snapshot: snapshot,
            tracks: tracks,
            coverURL: coverURL(for: snapshot),
            cachedBytes: effectiveBytes(for: snapshot),
            isExpanded: isExpanded,
            isManaging: isManaging,
            isDeleting: isDeleting,
            isWorkActive: isWorkActive,
            liveWorkFraction: isWorkActive ? liveFraction : nil,
            selectionKind: trackSelection.workSelectionKind(for: snapshot),
            selectedHashes: trackSelection.selectedHashes,
            retentionState: retentionState(for: snapshot),
            readyHashes: readyHashesByWork[snapshot.workID] ?? [],
            retainedHashes: retainedHashesByWork[snapshot.workID] ?? [],
            cachedBytesByHash: cachedBytesByHash,
            progressFractionProvider: { track in
                progressFraction(for: track, workID: snapshot.workID)
            },
            swipeTarget: $swipeTarget,
            onToggleWorkSelection: {
                trackSelection.toggleWork(snapshot)
            },
            onTapHeader: {
                if swipeTarget != nil {
                    withAnimation(.easeInOut(duration: 0.2)) { swipeTarget = nil }
                    return
                }
                if isManaging && tracks.count <= 1 {
                    trackSelection.toggleWork(snapshot)
                    return
                }
                withAnimation(.easeInOut(duration: 0.2)) {
                    if expandedWorkIDs.contains(snapshot.workID) {
                        expandedWorkIDs.remove(snapshot.workID)
                        if case .track(let wid, _)? = swipeTarget, wid == snapshot.workID {
                            swipeTarget = nil
                        }
                    } else {
                        expandedWorkIDs.insert(snapshot.workID)
                    }
                }
            },
            onToggleWorkLock: { toggleWorkLock(for: snapshot) },
            onCancelWorkCaching: {
                AudioCacheProgressStore.cancelCaching(
                    workID: snapshot.workID,
                    coordinator: prefetchCoordinator,
                    diskCache: audioDiskCache
                )
            },
            onDeleteWork: { prepareWorkRemoval([snapshot.workID]) },
            onTapTrack: { track in
                if swipeTarget != nil {
                    withAnimation(.easeInOut(duration: 0.2)) { swipeTarget = nil }
                    return
                }
                if isManaging {
                    trackSelection.toggleTrack(hash: track.hash)
                } else {
                    play(track, in: snapshot)
                }
            },
            onToggleTrackLock: { track in toggleTrackLock(track, workID: snapshot.workID) },
            onResumeWork: { Task { await resumeCaching(for: snapshot) } },
            onDeleteTrack: { track in prepareTrackRemoval([CachedTrackTarget(workID: snapshot.workID, hash: track.hash)]) }
        )
    }

    private func coverURL(for snapshot: CachedWorkMetadataSnapshot) -> URL? {
        if let url = URL(string: snapshot.coverURLString), url.scheme != nil {
            return url
        }
        return api?.coverURL(workId: snapshot.workID, type: "240x240")
    }

    private func effectiveBytes(for snapshot: CachedWorkMetadataSnapshot) -> Int64 {
        if let diskBytes = cachedBytesByWork[snapshot.workID], diskBytes > 0 {
            return diskBytes
        }
        return snapshot.tracks.values.reduce(Int64(0)) { partial, track in
            guard track.isComplete else { return partial }
            let (sum, overflow) = partial.addingReportingOverflow(track.size ?? 0)
            return overflow ? Int64.max : sum
        }
    }

    private func averageLiveFraction(for snapshot: CachedWorkMetadataSnapshot, tracks: [CachedTrackMetadata]) -> Double? {
        let incomplete = tracks.filter { !isTrackReady($0, workID: snapshot.workID) }
        let source = incomplete.isEmpty ? tracks : incomplete
        let fractions = source.compactMap { progressFraction(for: $0, workID: snapshot.workID) }
        guard !fractions.isEmpty else { return nil }
        return fractions.reduce(0, +) / Double(fractions.count)
    }

    private func isTrackReady(_ track: CachedTrackMetadata, workID: Int) -> Bool {
        if readyHashesByWork[workID]?.contains(track.hash) == true { return true }
        guard let progressStore, let key = AudioCacheKey(workId: workID, hash: track.hash) else {
            return track.isComplete
        }
        return progressStore.isReady(key)
    }

    private func progressFraction(for track: CachedTrackMetadata, workID: Int) -> Double? {
        if let progressStore,
           let key = AudioCacheKey(workId: workID, hash: track.hash),
           let live = progressStore.fraction(for: key) {
            return live
        }
        return track.progress
    }

    static func sortedTracks(of snapshot: CachedWorkMetadataSnapshot) -> [CachedTrackMetadata] {
        snapshot.tracks.values.sorted {
            $0.title.localizedStandardCompare($1.title) == .orderedAscending
        }
    }

    // MARK: - 磁盘对账

    private struct DiskReconciliation {
        var readyByWork: [Int: Set<String>] = [:]
        var retainedByWork: [Int: Set<String>] = [:]
        var cachedBytesByWork: [Int: Int64] = [:]
        var cachedBytesByHash: [String: Int64] = [:]
        var vanishedHashesByWork: [Int: [String]] = [:]
        var readyIdentifiers: Set<String> = []
    }

    private func reconcileWithDisk() async {
        let targets = snapshots
        guard !targets.isEmpty, let cache = audioDiskCache else {
            readyHashesByWork = [:]
            retainedHashesByWork = [:]
            cachedBytesByWork = [:]
            cachedBytesByHash = [:]
            return
        }
        let result = await Task.detached(priority: .utility) { () -> DiskReconciliation in
            var out = DiskReconciliation()
            for snapshot in targets {
                if Task.isCancelled { return out }
                var readySet: Set<String> = []
                var retainedSet: Set<String> = []
                var bytes: Int64 = 0
                var vanished: [String] = []
                for (hash, track) in snapshot.tracks {
                    guard let key = AudioCacheKey(workId: snapshot.workID, hash: hash) else { continue }
                    guard let manifest = try? cache.manifest(for: key) else {
                        if track.isComplete { vanished.append(hash) }
                        continue
                    }
                    if manifest.isFullyCached {
                        readySet.insert(hash)
                        out.readyIdentifiers.insert(key.stableIdentifier)
                    }
                    if manifest.cachedBytes > 0 {
                        out.cachedBytesByHash[hash] = manifest.cachedBytes
                    }
                    let (sum, overflow) = bytes.addingReportingOverflow(manifest.cachedBytes)
                    bytes = overflow ? Int64.max : sum
                    if manifest.isUserRetained {
                        retainedSet.insert(hash)
                    }
                }
                out.readyByWork[snapshot.workID] = readySet
                out.retainedByWork[snapshot.workID] = retainedSet
                out.cachedBytesByWork[snapshot.workID] = bytes
                if !vanished.isEmpty { out.vanishedHashesByWork[snapshot.workID] = vanished }
            }
            return out
        }.value
        guard !Task.isCancelled else { return }
        readyHashesByWork = result.readyByWork
        retainedHashesByWork = result.retainedByWork
        cachedBytesByWork = result.cachedBytesByWork
        cachedBytesByHash = result.cachedBytesByHash
        if let progressStore {
            progressStore.publish(ready: result.readyIdentifiers,
                                  active: progressStore.activeWorkIDs,
                                  scopedWorkIDs: Set(targets.map(\.workID)))
        }
        for (workID, hashes) in result.vanishedHashesByWork {
            store.removeTracks(workID: workID, hashes: hashes)
        }
    }

    // MARK: - 锁定保留

    enum WorkRetentionState: Equatable {
        case all
        case partial
        case none
    }

    private func retentionState(for snapshot: CachedWorkMetadataSnapshot) -> WorkRetentionState {
        let ready = readyHashesByWork[snapshot.workID]?.count
            ?? snapshot.tracks.values.filter { $0.isComplete }.count
        let retained = retainedHashesByWork[snapshot.workID]?.count ?? 0
        guard retained > 0 else { return .none }
        let targetCount = ready > 0 ? ready : snapshot.tracks.count
        guard targetCount > 0 else { return .none }
        return retained >= targetCount ? .all : .partial
    }

    private func toggleWorkLock(for snapshot: CachedWorkMetadataSnapshot) {
        guard let cache = audioDiskCache, !isDeleting else { return }
        let targetRetained = retentionState(for: snapshot) != .all
        let hashes = Array(snapshot.tracks.keys)
        Task {
            await Task.detached(priority: .utility) {
                for hash in hashes {
                    guard let key = AudioCacheKey(workId: snapshot.workID, hash: hash) else { continue }
                    try? cache.setUserRetained(key, retained: targetRetained)
                }
            }.value
            await reconcileWithDisk()
        }
    }

    private func toggleTrackLock(_ track: CachedTrackMetadata, workID: Int) {
        guard !isDeleting,
              let cache = audioDiskCache,
              let key = AudioCacheKey(workId: workID, hash: track.hash) else { return }
        let targetRetained = !(retainedHashesByWork[workID]?.contains(track.hash) ?? false)
        Task {
            let applied = await Task.detached(priority: .utility) { () -> Bool in
                do {
                    try cache.setUserRetained(key, retained: targetRetained)
                    return true
                } catch {
                    return false
                }
            }.value
            guard applied, !Task.isCancelled else { return }
            if targetRetained {
                retainedHashesByWork[workID, default: []].insert(track.hash)
            } else {
                retainedHashesByWork[workID]?.remove(track.hash)
            }
        }
    }

    // MARK: - 续传与离线播放

    private func resumeCaching(for snapshot: CachedWorkMetadataSnapshot) async {
        guard !isDeleting else { return }
        let allTracks = Self.sortedTracks(of: snapshot)
        let pending = allTracks.filter { !$0.isComplete && !isTrackReady($0, workID: snapshot.workID) }
        guard !pending.isEmpty else { return }
        guard let api, let coordinator = prefetchCoordinator else {
            errorMessage = NeiroLocalization.string("无法开始缓存")
            return
        }
        var requests: [AudioPrefetchRequest] = []
        for track in pending {
            let parts = track.hash.split(separator: "/")
            guard parts.count == 2,
                  let key = AudioCacheKey(workId: snapshot.workID, hash: track.hash),
                  let request = AudioPrefetchRequest(
                      key: key,
                      sourceURL: api.client.streamURL(workId: snapshot.workID, fileId: String(parts[1])),
                      workID: snapshot.workID,
                      sourceID: snapshot.sourceID,
                      title: snapshot.title,
                      circleName: snapshot.circleName,
                      coverURLString: snapshot.coverURLString,
                      tracks: allTracks,
                      pinRetained: retainedHashesByWork[snapshot.workID]?.contains(track.hash) ?? false) else { continue }
            requests.append(request)
        }
        guard !requests.isEmpty else {
            errorMessage = NeiroLocalization.string("无法开始缓存")
            return
        }
        errorMessage = nil
        for track in pending {
            if let key = AudioCacheKey(workId: snapshot.workID, hash: track.hash),
               let prog = track.progress {
                progressStore?.advance(key: key, fraction: prog)
            }
        }
        _ = await coordinator.prefetch(workID: snapshot.workID, requests: requests)
        await reconcileWithDisk()
    }

    private func play(_ track: CachedTrackMetadata, in snapshot: CachedWorkMetadataSnapshot) {
        guard !isDeleting else { return }
        guard TrackNode.isPlayableAudioTitle(track.title) else {
            ClipboardFeedback.showToast(message: NeiroLocalization.string("非音频文件不支持音频播放"))
            return
        }
        let sorted = Self.sortedTracks(of: snapshot)
        let ready = readyHashesByWork[snapshot.workID] ?? []
        let queue = sorted.filter {
            ready.contains($0.hash) && TrackNode.isPlayableAudioTitle($0.title)
        }
        let ordered: [CachedTrackMetadata]
        let startIndex: Int
        if let index = queue.firstIndex(where: { $0.hash == track.hash }) {
            ordered = queue
            startIndex = index
        } else {
            ordered = [track]
            startIndex = 0
        }
        let audioTracks = ordered.compactMap { makeAudioTrack($0, snapshot: snapshot) }
        guard !audioTracks.isEmpty else { return }
        AudioPlayerService.shared.playQueue(audioTracks, from: min(startIndex, audioTracks.count - 1))
    }

    private func makeAudioTrack(_ track: CachedTrackMetadata,
                                snapshot: CachedWorkMetadataSnapshot) -> AudioTrack? {
        let parts = track.hash.split(separator: "/")
        guard parts.count == 2, let fileID = parts.last.map(String.init),
              let rawURL = api?.client.streamURL(workId: snapshot.workID, fileId: fileID).absoluteString else {
            return nil
        }
        let cachedVAs = AudioTrack.normalizedVoiceActors(
            from: AudioPlayerService.shared.cachedWork(for: snapshot.workID)?.vas
        )
        let context = track.title.isEmpty
            ? nil
            : SubtitleTrackContext(workID: snapshot.workID,
                                   sourceID: snapshot.sourceID,
                                   relativePath: [track.title],
                                   trackHash: track.hash,
                                   duration: track.duration)
        return AudioTrack(id: "\(snapshot.workID)-\(track.hash)",
                          title: track.title,
                          streamUrl: rawURL,
                          artist: snapshot.circleName,
                          album: snapshot.title,
                          artworkUrl: snapshot.coverURLString,
                          duration: track.duration,
                          workId: snapshot.workID,
                          sourceId: snapshot.sourceID,
                          hash: track.hash,
                          mediaRoute: .asmrOne,
                          subtitleContext: context,
                          voiceActors: cachedVAs)
    }

    // MARK: - 删除确认与清理

    private var removalMessage: String {
        guard let pendingDeletion else { return "" }
        switch pendingDeletion {
        case .works(let ids):
            if ids.count == 1, let title = store.snapshot(for: ids[0])?.title {
                return String(format: NeiroLocalization.string("移除作品 %@"), title)
            }
            return String(format: NeiroLocalization.string("已选 %lld 部作品"), Int64(ids.count))
        case .tracks(let targets):
            if targets.count == 1,
               let target = targets.first,
               let track = store.snapshot(for: target.workID)?.tracks[target.hash] {
                let sizeText = track.size.map { ByteFormatter.humanReadable($0) } ?? ""
                return sizeText.isEmpty
                    ? track.title
                    : String(format: NeiroLocalization.string("%@ · %@"), track.title, sizeText)
            }
            return String(format: NeiroLocalization.string("已选 %lld 轨"), Int64(targets.count))
        }
    }

    private func prepareWorkRemoval(_ ids: [Int]) {
        let existing = ids.filter { store.snapshot(for: $0) != nil }
        guard !existing.isEmpty, !isDeleting else { return }
        swipeTarget = nil
        pendingDeletion = .works(existing)
        showDeleteConfirmation = true
    }

    private func prepareSelectedTracksRemoval() {
        var targets: [CachedTrackTarget] = []
        for snapshot in snapshots {
            for hash in snapshot.tracks.keys where trackSelection.isSelected(hash: hash) {
                targets.append(CachedTrackTarget(workID: snapshot.workID, hash: hash))
            }
        }
        prepareTrackRemoval(targets)
    }

    private func prepareTrackRemoval(_ targets: [CachedTrackTarget]) {
        guard !targets.isEmpty, !isDeleting else { return }
        swipeTarget = nil
        pendingDeletion = .tracks(targets)
        showDeleteConfirmation = true
    }

    private func executeDeletion(_ deletion: PendingDeletion) {
        guard !isDeleting, let cache = audioDiskCache else { return }
        switch deletion {
        case .works(let targets):
            deleteWorks(targets, cache: cache)
        case .tracks(let targets):
            deleteTracks(targets, cache: cache)
        }
    }

    private func deleteWorks(_ targets: [Int], cache: AudioDiskCache) {
        guard !targets.isEmpty else { return }
        mutationGeneration &+= 1
        isDeleting = true
        let coordinator = prefetchCoordinator
        Task {
            defer { isDeleting = false }
            for workID in targets { await coordinator?.cancel(workID: workID) }
            let outcome = await Task.detached(priority: .utility) { () -> (cleared: [Int], error: Error?) in
                var cleared: [Int] = []
                do {
                    for workID in targets {
                        if Task.isCancelled { throw CancellationError() }
                        _ = try cache.clearWork(workId: workID)
                        cleared.append(workID)
                    }
                    return (cleared, nil)
                } catch {
                    return (cleared, error)
                }
            }.value
            for workID in outcome.cleared {
                if let hashes = store.snapshot(for: workID)?.tracks.keys {
                    let keys = hashes.compactMap { AudioCacheKey(workId: workID, hash: $0) }
                    progressStore?.remove(keys: keys)
                    trackSelection.deselect(hashes: hashes)
                }
                store.removeWork(workID: workID)
            }
            integrityReport = nil
            if let error = outcome.error {
                errorMessage = NetworkErrorText.message(for: error, fallback: "本地文件操作失败，请重试")
            } else {
                errorMessage = nil
            }
        }
    }

    private func deleteTracks(_ targets: [CachedTrackTarget], cache: AudioDiskCache) {
        let grouped = Dictionary(grouping: targets, by: \.workID)
        guard !grouped.isEmpty else { return }
        mutationGeneration &+= 1
        isDeleting = true
        let coordinator = prefetchCoordinator
        Task {
            defer { isDeleting = false }
            var fullWorkRemovals: [Int] = []
            var partialTrackRemovals: [(workID: Int, hashes: [String], keys: [AudioCacheKey])] = []
            for (workID, items) in grouped {
                guard let snapshot = store.snapshot(for: workID) else { continue }
                let targetHashes = Array(Set(items.map(\.hash)))
                if targetHashes.count >= snapshot.tracks.count,
                   Set(targetHashes).isSuperset(of: snapshot.tracks.keys) {
                    fullWorkRemovals.append(workID)
                    await coordinator?.cancel(workID: workID)
                } else {
                    // 部分删轨前同样停止该作品的在途预取，避免删除后被合并写回复活。
                    await coordinator?.cancel(workID: workID)
                    let keys = targetHashes.compactMap { AudioCacheKey(workId: workID, hash: $0) }
                    partialTrackRemovals.append((workID, targetHashes, keys))
                }
            }
            let outcome = await Task.detached(priority: .utility) { () -> (works: [Int], partials: [(workID: Int, hashes: [String], keys: [AudioCacheKey])], error: Error?) in
                var clearedWorks: [Int] = []
                var clearedPartials: [(workID: Int, hashes: [String], keys: [AudioCacheKey])] = []
                do {
                    for workID in fullWorkRemovals {
                        if Task.isCancelled { throw CancellationError() }
                        _ = try cache.clearWork(workId: workID)
                        clearedWorks.append(workID)
                    }
                    for entry in partialTrackRemovals {
                        if Task.isCancelled { throw CancellationError() }
                        if !entry.keys.isEmpty {
                            _ = try cache.clearKeys(entry.keys)
                        }
                        clearedPartials.append(entry)
                    }
                    return (clearedWorks, clearedPartials, nil)
                } catch {
                    return (clearedWorks, clearedPartials, error)
                }
            }.value
            for workID in outcome.works {
                if let hashes = store.snapshot(for: workID)?.tracks.keys {
                    progressStore?.remove(keys: hashes.compactMap { AudioCacheKey(workId: workID, hash: $0) })
                    trackSelection.deselect(hashes: hashes)
                }
                store.removeWork(workID: workID)
            }
            for entry in outcome.partials {
                store.removeTracks(workID: entry.workID, hashes: entry.hashes)
                progressStore?.remove(keys: entry.keys)
                trackSelection.deselect(hashes: entry.hashes)
            }
            integrityReport = nil
            if let error = outcome.error {
                errorMessage = NetworkErrorText.message(for: error, fallback: "本地文件操作失败，请重试")
            } else {
                errorMessage = nil
            }
            await reconcileWithDisk()
        }
    }
}

// MARK: - 单页卡片（收起、展开、双层左滑删除）

private struct CachedWorkCard: View {
    let snapshot: CachedWorkMetadataSnapshot
    let tracks: [CachedTrackMetadata]
    let coverURL: URL?
    let cachedBytes: Int64
    let isExpanded: Bool
    let isManaging: Bool
    let isDeleting: Bool
    let isWorkActive: Bool
    let liveWorkFraction: Double?
    let selectionKind: CachedWorkSelectionKind
    let selectedHashes: Set<String>
    let retentionState: CachedWorksView.WorkRetentionState
    let readyHashes: Set<String>
    let retainedHashes: Set<String>
    let cachedBytesByHash: [String: Int64]
    let progressFractionProvider: (CachedTrackMetadata) -> Double?
    @Binding var swipeTarget: CachedSwipeTarget?

    let onToggleWorkSelection: () -> Void
    let onTapHeader: () -> Void
    let onToggleWorkLock: () -> Void
    let onCancelWorkCaching: () -> Void
    let onDeleteWork: () -> Void
    let onTapTrack: (CachedTrackMetadata) -> Void
    let onToggleTrackLock: (CachedTrackMetadata) -> Void
    let onResumeWork: () -> Void
    let onDeleteTrack: (CachedTrackMetadata) -> Void

    @Environment(\.isEnabled) private var isEnabled
    @State private var dragStartOffset: CGFloat?
    @State private var dragTranslation: CGFloat = 0

    private var isWorkSwipeOpen: Bool { swipeTarget == .work(snapshot.workID) }
    private var canSwipeWork: Bool { !isManaging && !isDeleting }

    private var cardOffset: CGFloat {
        let base = dragStartOffset ?? TimelineSwipeLayout.cardOffset(isOpen: isWorkSwipeOpen)
        guard canSwipeWork else { return base }
        return TimelineSwipeLayout.clampedOffset(
            origin: base,
            translation: dragTranslation,
            openOffset: TimelineSwipeLayout.cardOffset(isOpen: true)
        )
    }

    private var revealProgress: Double {
        TimelineSwipeLayout.revealProgress(
            offset: cardOffset,
            openOffset: TimelineSwipeLayout.cardOffset(isOpen: true)
        )
    }

    var body: some View {
        ZStack(alignment: .trailing) {
            if canSwipeWork {
                outerDeleteZone
            }

            VStack(alignment: .leading, spacing: 0) {
                headerRow
                if isExpanded {
                    expandedEntries
                }
            }
            .neiroCardSurface(cornerRadius: 12)
            .compositingGroup()
            .offset(x: cardOffset)
        }
        .clipped()
        .contentShape(Rectangle())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("cachedWorks.row.\(snapshot.workID)")
        .onChange(of: canSwipeWork) { _, enabled in
            if !enabled {
                if isWorkSwipeOpen { swipeTarget = nil }
                dragStartOffset = nil
                dragTranslation = 0
            }
        }
        .onDisappear {
            dragStartOffset = nil
            dragTranslation = 0
            if isWorkSwipeOpen { swipeTarget = nil }
        }
    }

    private var outerDeleteZone: some View {
        let hitDecision = DeleteHitDecision.resolve(isSwipeOpen: isWorkSwipeOpen && dragStartOffset == nil)
        return HStack(spacing: 0) {
            HStack(spacing: 2) {
                Circle().frame(width: 2, height: 2)
                Circle().frame(width: 2, height: 2)
            }
            .foregroundStyle(NeiroTheme.textTertiary)
            .frame(width: TimelineSwipeLayout.buttonGap, height: 48)
            .opacity(revealProgress)
            .allowsHitTesting(false)
            .accessibilityHidden(true)

            Button {
                guard DeleteHitDecision.resolve(isSwipeOpen: isWorkSwipeOpen && dragStartOffset == nil).shouldFireDelete else {
                    return
                }
                withAnimation(.easeInOut(duration: 0.2)) { swipeTarget = nil }
                onDeleteWork()
            } label: {
                Image(systemName: "trash.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: TimelineSwipeLayout.buttonWidth, height: 48)
                    .background(NeiroTheme.destructiveAccent)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(NeiroLocalization.string("删除"))
            .accessibilityHidden(!hitDecision.allowsHitTesting)
            .opacity(revealProgress)
            .allowsHitTesting(hitDecision.allowsHitTesting)
        }
    }

    private var headerRow: some View {
        HStack(spacing: 0) {
            if isManaging {
                Button(action: onToggleWorkSelection) {
                    CachedWorkSelectionMark(kind: selectionKind)
                        .padding(.leading, 12)
                        .padding(.trailing, 4)
                        .frame(minHeight: 72)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("cachedWorks.select.\(snapshot.workID)")
            }

            HStack(spacing: 8) {
                Button(action: onTapHeader) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(snapshot.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(NeiroTheme.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        workMetaLine
                    }
                    .padding(.leading, isManaging ? 64 : 72)
                    .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if !isManaging {
                    if isWorkActive {
                        Button(action: onCancelWorkCaching) {
                            Text(NeiroLocalization.string("取消"))
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(NeiroTheme.accentText)
                                .lineLimit(1)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(
                                    NeiroTheme.surface,
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .strokeBorder(NeiroTheme.accentText.opacity(0.65), lineWidth: 0.7)
                                )
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("cachedWorks.cancel.\(snapshot.workID)")
                    } else {
                        workLockButton
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 72, alignment: .leading)
            .background {
                NeiroInsetGradientArtworkLayer(
                    url: coverURL,
                    targetPointSize: CGSize(width: 240, height: 180),
                    inset: isManaging ? 4 : 7,
                    cornerRadius: 6,
                    maxArtworkWidth: 96,
                    widthRatio: 0.44
                )
            }
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .background {
            SubtitleRowInteractionView(
                isEnabled: isEnabled,
                canSwipe: canSwipeWork,
                canSwipeRight: isWorkSwipeOpen,
                handlesTap: false,
                onTap: {},
                onSwipeChanged: { translation in
                    guard canSwipeWork else { return }
                    let target = CachedSwipeTarget.work(snapshot.workID)
                    if dragStartOffset == nil {
                        dragStartOffset = TimelineSwipeLayout.cardOffset(isOpen: isWorkSwipeOpen)
                        if swipeTarget != target { swipeTarget = nil }
                    }
                    dragTranslation = translation
                },
                onSwipeEnded: { translation, cancelled in
                    guard let origin = dragStartOffset else { return }
                    let next = CachedSwipeTarget.resolvedAfterDragEnd(
                        origin: origin,
                        target: .work(snapshot.workID),
                        canDelete: canSwipeWork,
                        translationWidth: translation,
                        cancelled: cancelled
                    )
                    withAnimation(.easeInOut(duration: 0.2)) {
                        swipeTarget = next
                        dragTranslation = 0
                        dragStartOffset = nil
                    }
                }
            )
            .accessibilityHidden(true)
        }
    }

    private var workMetaLine: some View {
        let trackCountText = String(format: NeiroLocalization.string("%lld 轨"), Int64(tracks.count))
        let hasLive = isWorkActive
        let liveText: String? = {
            guard hasLive else { return nil }
            if let liveWorkFraction {
                return "\(Int(min(max(liveWorkFraction, 0), 1) * 100))%"
            }
            return "0%"
        }()

        return HStack(spacing: 5) {
            if !snapshot.sourceID.isEmpty {
                Text(snapshot.sourceID)
                    .font(.caption.monospaced().weight(.semibold))
                    .foregroundStyle(NeiroTheme.accentText)
                    .fixedSize()
                Text("·")
                    .font(.caption)
                    .foregroundStyle(NeiroTheme.textTertiary)
            }
            Text(trackCountText)
                .font(.caption)
                .foregroundStyle(NeiroTheme.textSecondary)
                .monospacedDigit()
            if let liveText {
                Text("·")
                    .font(.caption)
                    .foregroundStyle(NeiroTheme.textTertiary)
                Text(liveText)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(NeiroTheme.accentText)
                    .monospacedDigit()
            } else if cachedBytes > 0 {
                Text("·")
                    .font(.caption)
                    .foregroundStyle(NeiroTheme.textTertiary)
                Text(ByteFormatter.humanReadable(cachedBytes))
                    .font(.caption)
                    .foregroundStyle(NeiroTheme.textSecondary)
                    .monospacedDigit()
            }
        }
        .lineLimit(1)
    }

    private var workLockButton: some View {
        Button(action: onToggleWorkLock) {
            Group {
                switch retentionState {
                case .all:
                    Image(systemName: "lock.fill")
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundStyle(NeiroTheme.accentCrimson)
                case .partial:
                    Image(systemName: "lock")
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundStyle(NeiroTheme.accentCrimson)
                case .none:
                    Image(systemName: "lock")
                        .font(.system(size: 14.5, weight: .regular))
                        .foregroundStyle(NeiroTheme.textTertiary)
                }
            }
            .frame(width: 32, height: 32)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(NeiroLocalization.string("锁定"))
    }

    // MARK: - 展开后的子音轨（对齐 ListeningTimeline 圆点连线 + 错位小尺寸勾选圈 + 32×32 左滑删除）

    private var expandedEntries: some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider().overlay(NeiroTheme.hairline)
                .padding(.bottom, 2)

            ForEach(Array(tracks.enumerated()), id: \.element.hash) { index, track in
                CachedTrackSwipeRow(
                    workID: snapshot.workID,
                    track: track,
                    isLast: index == tracks.count - 1,
                    isManaging: isManaging,
                    isDeleting: isDeleting,
                    isWorkActive: isWorkActive,
                    isSelected: selectedHashes.contains(track.hash),
                    isReady: readyHashes.contains(track.hash),
                    isRetained: retainedHashes.contains(track.hash),
                    cachedBytes: cachedBytesByHash[track.hash],
                    progressFraction: progressFractionProvider(track),
                    swipeTarget: $swipeTarget,
                    onTap: { onTapTrack(track) },
                    onToggleLock: { onToggleTrackLock(track) },
                    onCancelCaching: onCancelWorkCaching,
                    onResumeWork: onResumeWork,
                    onDelete: { onDeleteTrack(track) }
                )
            }
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 10)
    }
}

private struct CachedTrackSwipeRow: View {
    let workID: Int
    let track: CachedTrackMetadata
    let isLast: Bool
    let isManaging: Bool
    let isDeleting: Bool
    let isWorkActive: Bool
    let isSelected: Bool
    let isReady: Bool
    let isRetained: Bool
    let cachedBytes: Int64?
    let progressFraction: Double?
    @Binding var swipeTarget: CachedSwipeTarget?

    let onTap: () -> Void
    let onToggleLock: () -> Void
    let onCancelCaching: () -> Void
    let onResumeWork: () -> Void
    let onDelete: () -> Void

    @Environment(\.isEnabled) private var isEnabled
    @State private var dragStartOffset: CGFloat?
    @State private var dragTranslation: CGFloat = 0

    private var target: CachedSwipeTarget { .track(workID: workID, hash: track.hash) }
    private var isOpen: Bool { swipeTarget == target }
    private var canSwipe: Bool { !isManaging && !isDeleting }

    private var rowOffset: CGFloat {
        let base = dragStartOffset ?? TimelineSwipeLayout.entryOffset(isOpen: isOpen)
        guard canSwipe else { return base }
        return TimelineSwipeLayout.clampedOffset(
            origin: base,
            translation: dragTranslation,
            openOffset: TimelineSwipeLayout.entryOffset(isOpen: true)
        )
    }

    private var revealProgress: Double {
        TimelineSwipeLayout.revealProgress(
            offset: rowOffset,
            openOffset: TimelineSwipeLayout.entryOffset(isOpen: true)
        )
    }

    var body: some View {
        ZStack(alignment: .trailing) {
            if canSwipe {
                innerDeleteButton
            }

            HStack(alignment: .top, spacing: 8) {
                if isManaging {
                    Button(action: onTap) {
                        HStack(alignment: .top, spacing: 8) {
                            // 管理态下故意向右错开并缩小为 14pt，与外层 18pt 作品勾选圈明确区分层级。
                            CachedTrackSelectionRing(isSelected: isSelected)
                                .padding(.top, 2)

                            VStack(alignment: .leading, spacing: 4) {
                                Text(track.title)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(NeiroTheme.textPrimary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)

                                trackMetaLine
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("cachedTrack.play.\(track.hash)")
                } else {
                    VStack(spacing: 5) {
                        Circle()
                            .fill(NeiroTheme.accentCrimson.opacity(0.75))
                            .frame(width: 4.5, height: 4.5)
                        if !isLast {
                            RoundedRectangle(cornerRadius: 1, style: .continuous)
                                .fill(NeiroTheme.hairline)
                                .frame(width: 1, height: 22)
                        }
                    }
                    .frame(width: 8)
                    .padding(.top, 6)

                    Button(action: onTap) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(track.title)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(NeiroTheme.textPrimary)
                                .lineLimit(1)
                                .truncationMode(.middle)

                            trackMetaLine
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("cachedTrack.play.\(track.hash)")
                }

                if !isManaging {
                    if isWorkActive && !isReady && (!track.isComplete || progressFraction != nil) {
                        Button(action: onCancelCaching) {
                            Text(NeiroLocalization.string("取消"))
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(NeiroTheme.accentText)
                                .lineLimit(1)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(
                                    NeiroTheme.surface,
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .strokeBorder(NeiroTheme.accentText.opacity(0.65), lineWidth: 0.7)
                                )
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    } else if !track.isComplete && !isReady {
                        Button(action: onResumeWork) {
                            Text(NeiroLocalization.string("继续缓存"))
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(NeiroTheme.accentText)
                                .lineLimit(1)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 6)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("cachedTrack.resume.\(track.hash)")
                    } else {
                        Button(action: onToggleLock) {
                            Image(systemName: isRetained ? "lock.fill" : "lock")
                                .font(.system(size: 13.5, weight: isRetained ? .semibold : .regular))
                                .foregroundStyle(isRetained ? NeiroTheme.accentCrimson : NeiroTheme.textTertiary)
                                .frame(width: 28, height: 28)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("cachedTrack.lock.\(track.hash)")
                    }
                }
            }
            .padding(.leading, isManaging ? 18 : 0)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .background(NeiroTheme.surface)
            .background {
                SubtitleRowInteractionView(
                    isEnabled: isEnabled,
                    canSwipe: canSwipe,
                    canSwipeRight: isOpen,
                    handlesTap: false,
                    onTap: {},
                    onSwipeChanged: { translation in
                        guard canSwipe else { return }
                        if dragStartOffset == nil {
                            dragStartOffset = TimelineSwipeLayout.entryOffset(isOpen: isOpen)
                            if swipeTarget != target { swipeTarget = nil }
                        }
                        dragTranslation = translation
                    },
                    onSwipeEnded: { translation, cancelled in
                        guard let origin = dragStartOffset else { return }
                        let next = CachedSwipeTarget.resolvedAfterDragEnd(
                            origin: origin,
                            target: target,
                            canDelete: canSwipe,
                            translationWidth: translation,
                            cancelled: cancelled
                        )
                        withAnimation(.easeInOut(duration: 0.2)) {
                            swipeTarget = next
                            dragTranslation = 0
                            dragStartOffset = nil
                        }
                    }
                )
                .accessibilityHidden(true)
            }
            .offset(x: rowOffset)
        }
        .clipped()
        .contentShape(Rectangle())
        .onChange(of: canSwipe) { _, enabled in
            if !enabled {
                if isOpen { swipeTarget = nil }
                dragStartOffset = nil
                dragTranslation = 0
            }
        }
        .onDisappear {
            dragStartOffset = nil
            dragTranslation = 0
            if isOpen { swipeTarget = nil }
        }
    }

    private var trackMetaLine: some View {
        let baseText = CachedWorkMetadataFormat.trackMetadataText(
            track: track,
            cachedBytes: cachedBytes
        )
        return HStack(spacing: 4) {
            if !baseText.isEmpty {
                Text(baseText)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(NeiroTheme.textSecondary)
            }
            if !isReady, let progressFraction, progressFraction.isFinite {
                if !baseText.isEmpty {
                    Text("·")
                        .font(.caption2)
                        .foregroundStyle(NeiroTheme.textTertiary)
                }
                Text("\(Int(min(max(progressFraction, 0), 1) * 100))%")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(NeiroTheme.accentText)
            }
        }
        .lineLimit(1)
    }

    private var innerDeleteButton: some View {
        let hitDecision = DeleteHitDecision.resolve(isSwipeOpen: isOpen && dragStartOffset == nil)
        return Button {
            guard DeleteHitDecision.resolve(isSwipeOpen: isOpen && dragStartOffset == nil).shouldFireDelete else {
                return
            }
            withAnimation(.easeInOut(duration: 0.2)) { swipeTarget = nil }
            onDelete()
        } label: {
            Image(systemName: "trash.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 32, height: 32)
                .background(
                    NeiroTheme.destructiveAccent,
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
                .frame(width: TimelineSwipeLayout.entryButtonWidth, height: 44, alignment: .trailing)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(NeiroLocalization.string("删除"))
        .accessibilityHidden(!hitDecision.allowsHitTesting)
        .opacity(revealProgress)
        .allowsHitTesting(hitDecision.allowsHitTesting)
    }
}

// MARK: - 勾选指示圈（外层 18pt 与内层 14pt 分层展示）

private struct CachedWorkSelectionMark: View {
    let kind: CachedWorkSelectionKind

    var body: some View {
        ZStack {
            switch kind {
            case .all:
                Circle().fill(NeiroTheme.accentCrimson)
                Image(systemName: "checkmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Color.white)
            case .partial:
                Circle().fill(NeiroTheme.accentCrimson)
                Image(systemName: "minus")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Color.white)
            case .none:
                Circle().strokeBorder(NeiroTheme.textTertiary.opacity(0.6), lineWidth: 1.5)
            }
        }
        .frame(width: 18, height: 18)
        .accessibilityHidden(true)
    }
}

private struct CachedTrackSelectionRing: View {
    let isSelected: Bool

    var body: some View {
        ZStack {
            if isSelected {
                Circle().fill(NeiroTheme.accentCrimson)
                Image(systemName: "checkmark")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(Color.white)
            } else {
                Circle().strokeBorder(NeiroTheme.textTertiary.opacity(0.6), lineWidth: 1.35)
            }
        }
        .frame(width: 14, height: 14)
        .accessibilityHidden(true)
    }
}

// MARK: - 可测纯逻辑（多轨/单轨选择、格式化与双层左滑仲裁）

enum CachedWorkSelectionKind: Equatable, Sendable {
    case none
    case partial
    case all
}

struct CachedTrackSelectionState: Equatable, Sendable {
    private(set) var selectedHashes: Set<String> = []

    var selectedCount: Int { selectedHashes.count }
    var isEmpty: Bool { selectedHashes.isEmpty }

    func isSelected(hash: String) -> Bool {
        selectedHashes.contains(hash)
    }

    func workSelectionKind(for snapshot: CachedWorkMetadataSnapshot) -> CachedWorkSelectionKind {
        let hashes = Set(snapshot.tracks.keys)
        guard !hashes.isEmpty else { return .none }
        let matched = hashes.filter { selectedHashes.contains($0) }.count
        if matched == 0 { return .none }
        return matched >= hashes.count ? .all : .partial
    }

    mutating func toggleTrack(hash: String) {
        if selectedHashes.contains(hash) {
            selectedHashes.remove(hash)
        } else {
            selectedHashes.insert(hash)
        }
    }

    mutating func toggleWork(_ snapshot: CachedWorkMetadataSnapshot) {
        let hashes = Set(snapshot.tracks.keys)
        guard !hashes.isEmpty else { return }
        if hashes.isSubset(of: selectedHashes) {
            selectedHashes.subtract(hashes)
        } else {
            selectedHashes.formUnion(hashes)
        }
    }

    mutating func toggleSelectAll(snapshots: [CachedWorkMetadataSnapshot]) {
        let all = Set(snapshots.flatMap { $0.tracks.keys })
        guard !all.isEmpty else { return }
        if all.isSubset(of: selectedHashes) {
            selectedHashes.removeAll()
        } else {
            selectedHashes = all
        }
    }

    mutating func deselect(hashes: some Sequence<String>) {
        selectedHashes.subtract(hashes)
    }

    mutating func prune(validHashes: Set<String>) {
        selectedHashes.formIntersection(validHashes)
    }

    mutating func clear() {
        selectedHashes.removeAll()
    }
}

enum CachedWorkMetadataFormat {
    /// 按紧凑格式拼接子音轨元信息（如 `MP3 · 17:42 · 26 MB`），不附带「音轨 N」编号前缀。
    static func trackMetadataText(track: CachedTrackMetadata, cachedBytes: Int64? = nil) -> String {
        var parts: [String] = []
        let ext = URL(fileURLWithPath: track.title).pathExtension.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if TrackNode.supportedAudioExtensions.contains(ext) {
            parts.append(ext.uppercased())
        }
        if let duration = track.duration, duration.isFinite, duration > 0, duration < 1_000_000 {
            let total = Int(duration)
            parts.append(String(format: "%ld:%02ld", total / 60, total % 60))
        }
        if let cachedBytes, cachedBytes > 0 {
            parts.append(ByteFormatter.humanReadable(cachedBytes))
        } else if track.isComplete, let size = track.size, size > 0 {
            parts.append(ByteFormatter.humanReadable(size))
        }
        return parts.joined(separator: " · ")
    }
}

enum CachedSwipeTarget: Equatable, Sendable {
    case work(Int)
    case track(workID: Int, hash: String)

    static func resolvedAfterDragEnd(
        origin: CGFloat,
        target: CachedSwipeTarget,
        canDelete: Bool,
        translationWidth: CGFloat,
        cancelled: Bool
    ) -> CachedSwipeTarget? {
        guard canDelete else { return nil }
        let decision = cancelled ? RowInteractionDecision.none
            : RowInteractionDecision.resolveDrag(translationWidth: translationWidth, translationHeight: 0)
        switch decision {
        case .open: return target
        case .close: return nil
        default: return origin < 0 ? target : nil
        }
    }
}
