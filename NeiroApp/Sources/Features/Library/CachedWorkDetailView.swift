import SwiftUI

/// 单部已缓存作品的下钻页：列出快照内的音轨，并支持逐轨锁定、删除与续传未完成音轨。
///
/// 快照元数据来自 `CachedWorkMetadataStore`，完整缓存判定与保留标记来自磁盘清单；
/// 点击已完整缓存的音轨直接构造 `AudioTrack` 交给播放器，由资源加载器走本地缓存快速通道。
struct CachedWorkDetailView: View {
    let workID: Int
    /// 续传入口扩展点：非 nil 时优先回调上层；nil 时本页用环境内的协调器自建请求续传。
    var onResumeCaching: (([AudioCacheKey]) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(\.asmrAPI) private var api
    @Environment(\.audioDiskCache) private var audioDiskCache
    @Environment(\.audioPrefetchCoordinator) private var prefetchCoordinator
    @Environment(\.audioCacheProgressStore) private var progressStore

    /// 已完整缓存（清单 `status == .complete`）的 hash，用于离线快速通道判定。
    @State private var readyHashes: Set<String> = []
    /// 清单内 `isUserRetained` 为真的 hash。
    @State private var retainedHashes: Set<String> = []
    /// 各音轨的实际缓存占用字节（来自清单），用于展示真实体积。
    @State private var cachedBytesByHash: [String: Int64] = [:]
    @State private var openSwipeID: String?
    @State private var pendingHash: String?
    @State private var showDeleteConfirmation = false
    @State private var isDeleting = false
    @State private var errorMessage: String?
    /// 空态返回只请求一次，避免重复 `dismiss` 波及父级展柜。
    @State private var hasRequestedEmptyDismiss = false

    private var store: CachedWorkMetadataStore { CachedWorkMetadataStore.shared }
    private var snapshot: CachedWorkMetadataSnapshot? { store.snapshot(for: workID) }

    /// 按标题自然数字序升序排列，使音轨严格按专辑原生的 Track 01, 02... 顺序呈现。
    private var tracks: [CachedTrackMetadata] {
        (snapshot?.tracks.values.map { $0 } ?? []).sorted {
            $0.title.localizedStandardCompare($1.title) == .orderedAscending
        }
    }

    private var orderedHashes: [String] { tracks.map(\.hash) }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                summaryCard
                if let errorMessage {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(NeiroTheme.dangerText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if tracks.isEmpty {
                    InlineEmptyState(title: "暂无相关作品缓存", systemImage: "cube.box")
                } else {
                    ForEach(tracks, id: \.hash) { track in trackRow(track) }
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, TransparentHeaderStyle.secondary.slotHeight + 12)
            .miniPlayerContentPadding()
        }
        .background(NeiroTheme.background, ignoresSafeAreaEdges: .bottom)
        .transparentHeader(.secondary, NeiroLocalization.string("离线缓存"), onBack: { dismiss() })
        .floatingConfirmation(NeiroLocalization.string("移除"), isPresented: $showDeleteConfirmation,
                              message: removalMessage,
                              confirmTitle: NeiroLocalization.string("删除"), onConfirm: {
            let hash = pendingHash
            pendingHash = nil
            if let hash { deleteTrack(hash) }
        })
        .task(id: orderedHashes) {
            await refreshManifestFlags()
            await reconcileProgress()
        }
        .onChange(of: orderedHashes) { _, hashes in
            if let openSwipeID, !hashes.contains(openSwipeID) { self.openSwipeID = nil }
            // 快照音轨被外部对账修剪至空时本页亦无内容，同样退回展柜。
            if hashes.isEmpty { dismissEmptiedWork() }
        }
    }

    // MARK: - 顶部汇总

    private var summaryCard: some View {
        HStack(spacing: 12) {
            if let cover = snapshot?.coverURLString, let url = URL(string: cover) {
                RemoteImage(url: url,
                            contentMode: .fill,
                            targetPointSize: CGSize(width: 56, height: 56))
                    .frame(width: 56, height: 56)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(snapshot?.title ?? "")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textPrimary)
                    .lineLimit(2)
                    .truncationMode(.tail)
                HStack(spacing: 8) {
                    Text(totalBytesText)
                        .font(.caption)
                        .foregroundStyle(NeiroTheme.textSecondary)
                        .monospacedDigit()
                    if !sourceIDText.isEmpty {
                        Text(sourceIDText)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(NeiroTheme.textSecondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(NeiroTheme.controlFill, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .neiroCardSurface(cornerRadius: 14)
    }

    /// 顶栏总占用：优先用清单记录的实际缓存字节；未对账时只计入已完整音轨的远端大小。
    private var totalBytesText: String {
        if !cachedBytesByHash.isEmpty {
            var total: Int64 = 0
            for bytes in cachedBytesByHash.values {
                let (sum, overflow) = total.addingReportingOverflow(bytes)
                total = overflow ? Int64.max : sum
            }
            return ByteFormatter.humanReadable(total)
        }
        let bytes = tracks.filter { $0.isComplete }.reduce(Int64(0)) { partial, track in
            let (sum, overflow) = partial.addingReportingOverflow(track.size ?? 0)
            return overflow ? Int64.max : sum
        }
        return ByteFormatter.humanReadable(bytes)
    }

    private var sourceIDText: String {
        guard let sourceID = snapshot?.sourceID, !sourceID.isEmpty else { return "" }
        return sourceID
    }

    // MARK: - 音轨行

    private func trackRow(_ track: CachedTrackMetadata) -> some View {
        SubtitleSwipeDeleteRow(id: track.hash,
                               openID: $openSwipeID,
                               enabled: !isDeleting,
                               accessibilityLabel: NeiroLocalization.string("删除"),
                               onDelete: { prepareRemoval(track.hash) }) {
            HStack(spacing: 12) {
                Button { play(track) } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(track.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(NeiroTheme.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        // 行元信息取 accentText 而非填充主色：小字对比度由主题的文本强调色保证。
                        Text(trackDetailText(track))
                            .font(.caption)
                            .foregroundStyle(NeiroTheme.accentText)
                            .lineLimit(1)
                            .monospacedDigit()
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(track.title)
                .accessibilityValue(trackDetailText(track))
                .accessibilityIdentifier("cachedTrack.play.\(track.hash)")
                if !track.isComplete && !isReady(track) { resumeButton(track) }
                lockButton(track)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .neiroCardSurface(cornerRadius: 14)
        }
        .disabled(isDeleting)
    }

    /// 未完成音轨的续传入口：本页自建预取请求，协调器按清单缺口补写即从断点继续。
    private func resumeButton(_ track: CachedTrackMetadata) -> some View {
        Button { Task { await resumeCaching() } } label: {
            Text(NeiroLocalization.string("继续缓存"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(NeiroTheme.accentText)
                .lineLimit(1)
                .padding(.horizontal, 6)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("cachedTrack.resume.\(track.hash)")
    }

    private func lockButton(_ track: CachedTrackMetadata) -> some View {
        Button { toggleRetained(track) } label: {
            Image(systemName: retainedHashes.contains(track.hash) ? "lock.fill" : "lock")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(retainedHashes.contains(track.hash)
                                 ? NeiroTheme.accentCrimson : NeiroTheme.textSecondary)
                .frame(width: 32, height: 32)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(NeiroLocalization.string("缓存"))
        .accessibilityAddTraits(retainedHashes.contains(track.hash) ? .isSelected : [])
        .accessibilityIdentifier("cachedTrack.lock.\(track.hash)")
    }

    /// 时长、实际缓存占用与未完成百分比拼成一条数据行，均缺失时回落为轨道 hash。
    private func trackDetailText(_ track: CachedTrackMetadata) -> String {
        var parts: [String] = []
        if let duration = track.duration, duration.isFinite, duration > 0,
           duration < 1_000_000 {
            // 上界守卫：超出可表示范围的有限大数会让 Int(Double) 直接 trap。
            let total = Int(duration)
            parts.append(String(format: "%ld:%02ld", total / 60, total % 60))
        }
        // 用清单记录的实际占用，而非远端文件大小；未完成音轨无清单时不回落远端大小，避免虚报占用。
        if let bytes = cachedBytesByHash[track.hash], bytes > 0 {
            parts.append(ByteFormatter.humanReadable(bytes))
        } else if track.isComplete, let size = track.size, size > 0 {
            parts.append(ByteFormatter.humanReadable(size))
        }
        if !isReady(track), let progress = progressFraction(for: track) {
            parts.append(Self.percentageText(progress))
        }
        if parts.isEmpty { parts.append(track.hash) }
        return parts.joined(separator: " · ")
    }

    /// 单轨进度：跨页发布源的实时值优先，缺省回落快照记录的占比。
    private func progressFraction(for track: CachedTrackMetadata) -> Double? {
        if let progressStore = progressStore,
           let key = AudioCacheKey(workId: workID, hash: track.hash),
           let live = progressStore.fraction(for: key) {
            return live
        }
        return track.progress
    }

    /// 单轨是否已完整缓存：本页清单对账结果优先，跨页发布源作为补充。
    private func isReady(_ track: CachedTrackMetadata) -> Bool {
        if readyHashes.contains(track.hash) { return true }
        guard let progressStore = progressStore,
              let key = AudioCacheKey(workId: workID, hash: track.hash) else { return false }
        return progressStore.isReady(key)
    }

    /// 未完成音轨的缓存百分比；进度已夹紧到 0…1。
    private static func percentageText(_ progress: Double) -> String {
        String(format: "%.0f%%", Swift.min(Swift.max(progress, 0), 1) * 100)
    }

    // MARK: - 续传

    /// 续传本作品全部未完成音轨：`onResumeCaching` 非 nil 时只回调上层（扩展点），
    /// 否则按快照自建预取请求交给协调器；请求整体为空时给出一次行内提示而非静默返回。
    private func resumeCaching() async {
        guard !isDeleting else { return }
        let pending = tracks.filter { !$0.isComplete }
        let keys = pending.compactMap { AudioCacheKey(workId: workID, hash: $0.hash) }
        guard !keys.isEmpty else { return }
        if let handler = onResumeCaching {
            handler(keys)
            return
        }
        guard let snapshot = snapshot, let api = api,
              let coordinator = prefetchCoordinator else {
            errorMessage = NeiroLocalization.string("无法开始缓存")
            return
        }
        // `tracks:` 传该作品全量音轨：落库时整表覆盖，与 `WorkDetailView.startCaching` 语义一致。
        let allTracks = Array(snapshot.tracks.values)
        var requests: [AudioPrefetchRequest] = []
        for track in pending {
            // hash 恰含 `workId/fileId` 两段；段数不符的条目跳过，不参与地址拼装。
            let parts = track.hash.split(separator: "/")
            guard parts.count == 2,
                  let key = AudioCacheKey(workId: workID, hash: track.hash),
                  let request = AudioPrefetchRequest(
                      key: key,
                      sourceURL: api.client.streamURL(workId: workID, fileId: String(parts[1])),
                      workID: workID,
                      sourceID: snapshot.sourceID,
                      title: snapshot.title,
                      circleName: snapshot.circleName,
                      coverURLString: snapshot.coverURLString,
                      tracks: allTracks,
                      pinRetained: retainedHashes.contains(track.hash)) else { continue }
            requests.append(request)
        }
        guard !requests.isEmpty else {
            errorMessage = NeiroLocalization.string("无法开始缓存")
            return
        }
        errorMessage = nil
        // 续传启动前把快照已有的断点进度写入发布源，避免点继续缓存时进度从 99% 瞬间归零。
        for track in pending {
            if let key = AudioCacheKey(workId: workID, hash: track.hash),
               let prog = track.progress {
                AudioCacheProgressStore.shared.advance(key: key, fraction: prog)
            }
        }
        // 批次终态不作行内归因：就绪与否一律以随后的清单对账为准。
        _ = await coordinator.prefetch(workID: workID, requests: requests)
        // 缓存结束后重新对账：行内进度与就绪状态收敛到磁盘清单真值。
        await refreshManifestFlags()
        await reconcileProgress()
    }

    // MARK: - 进度对账

    /// 本作品全量清单在后台批量读取后发布到跨页进度源；发布源缺失时整段跳过。
    /// 就绪集用 `AudioCacheKey.stableIdentifier`，在册作品由 `publish` 内部并入。
    private func reconcileProgress() async {
        guard let progressStore = progressStore else { return }
        let targetWorkID = workID
        let hashes = orderedHashes
        let cache = audioDiskCache
        let ready = await Task.detached(priority: .utility) { () -> Set<String> in
            var identifiers: Set<String> = []
            guard let cache = cache else { return identifiers }
            for hash in hashes {
                if Task.isCancelled { return identifiers }
                guard let key = AudioCacheKey(workId: targetWorkID, hash: hash),
                      let manifest = try? cache.manifest(for: key),
                      manifest.isFullyCached else { continue }
                identifiers.insert(key.stableIdentifier)
            }
            return identifiers
        }.value
        guard !Task.isCancelled else { return }
        // 只替换本作品范围的键，展柜与其他作品已发布就绪的标记不被本次对账清掉。
        progressStore.publish(ready: ready,
                              active: progressStore.activeWorkIDs,
                              scopedWorkIDs: [targetWorkID])
    }

    // MARK: - 清单状态

    /// 后台批量读取本作品清单；写入代次与清单均属文件系统状态，不在主线程读取。
    private func refreshManifestFlags() async {
        let hashes = orderedHashes
        guard !hashes.isEmpty else {
            readyHashes = []
            retainedHashes = []
            cachedBytesByHash = [:]
            return
        }
        guard let cache = audioDiskCache else {
            readyHashes = []
            retainedHashes = []
            cachedBytesByHash = [:]
            return
        }
        let flags = await Task.detached(priority: .utility) { () -> (ready: Set<String>, retained: Set<String>, bytes: [String: Int64]) in
            var ready: Set<String> = []
            var retained: Set<String> = []
            var bytes: [String: Int64] = [:]
            for hash in hashes {
                if Task.isCancelled { return (ready, retained, bytes) }
                guard let key = AudioCacheKey(workId: workID, hash: hash) else { continue }
                guard let manifest = try? cache.manifest(for: key),
                      manifest.contentLength > 0 else { continue }
                if manifest.isFullyCached { ready.insert(hash) }
                if manifest.isUserRetained { retained.insert(hash) }
                bytes[hash] = manifest.cachedBytes
            }
            return (ready, retained, bytes)
        }.value
        guard !Task.isCancelled else { return }
        readyHashes = flags.ready
        retainedHashes = flags.retained
        cachedBytesByHash = flags.bytes
    }

    // MARK: - 离线播放

    /// 只把已完整缓存的音轨放进队列，播放器资源加载器据此走本地快速通道而不回源。
    private func play(_ track: CachedTrackMetadata) {
        guard !isDeleting else { return }
        let queue = tracks.filter { readyHashes.contains($0.hash) }
        let ordered: [CachedTrackMetadata]
        let startIndex: Int
        if let index = queue.firstIndex(where: { $0.hash == track.hash }) {
            ordered = queue
            startIndex = index
        } else {
            // 目标音轨未完整缓存：单曲队列交给播放器自行回源。
            ordered = [track]
            startIndex = 0
        }
        let audioTracks = ordered.compactMap(makeAudioTrack)
        guard !audioTracks.isEmpty else { return }
        AudioPlayerService.shared.playQueue(audioTracks, from: min(startIndex, audioTracks.count - 1))
    }

    /// 复用主站流地址拼装：hash 恰含 `workId/fileId` 两段，地址由 `APIClient.streamURL` 生成。
    private func makeAudioTrack(_ track: CachedTrackMetadata) -> AudioTrack? {
        let parts = track.hash.split(separator: "/")
        guard parts.count == 2, let fileID = parts.last.map(String.init) else { return nil }
        let streamURL = api?.client.streamURL(workId: workID, fileId: fileID)
        guard let rawURL = streamURL?.absoluteString else { return nil }
        let cachedVAs = AudioTrack.normalizedVoiceActors(
            from: AudioPlayerService.shared.cachedWork(for: workID)?.vas
        )
        return AudioTrack(id: "\(workID)-\(track.hash)",
                          title: track.title,
                          streamUrl: rawURL,
                          artist: snapshot?.circleName,
                          album: snapshot?.title,
                          artworkUrl: snapshot?.coverURLString,
                          duration: track.duration,
                          workId: workID,
                          sourceId: snapshot?.sourceID,
                          hash: track.hash,
                          mediaRoute: .asmrOne,
                          voiceActors: cachedVAs)
    }

    // MARK: - 锁定与删除

    private func toggleRetained(_ track: CachedTrackMetadata) {
        guard !isDeleting, let key = AudioCacheKey(workId: workID, hash: track.hash) else { return }
        // 必须用共享实例：自建实例与播放链路各持独立锁，会与同一目录的读写产生竞态。
        guard let cache = audioDiskCache else { return }
        let retained = !retainedHashes.contains(track.hash)
        Task {
            let applied = await Task.detached(priority: .utility) { () -> Bool in
                do {
                    try cache.setUserRetained(key, retained: retained)
                    return true
                } catch {
                    return false
                }
            }.value
            guard applied, !Task.isCancelled else { return }
            if retained { retainedHashes.insert(track.hash) }
            else { retainedHashes.remove(track.hash) }
        }
    }

    private var removalMessage: String {
        guard let pendingHash, let track = snapshot?.tracks[pendingHash] else { return "" }
        return String(format: NeiroLocalization.string("%@ · %@"),
                      track.title,
                      track.size.map { ByteFormatter.humanReadable($0) } ?? "")
    }

    private func prepareRemoval(_ hash: String) {
        guard snapshot?.tracks[hash] != nil, !isDeleting else { return }
        openSwipeID = nil
        pendingHash = hash
        showDeleteConfirmation = true
    }

    /// 先删缓存条目再删快照：条目清理失败时保留元数据，避免行内出现无法播放的残留。
    private func deleteTrack(_ hash: String) {
        guard !isDeleting, let key = AudioCacheKey(workId: workID, hash: hash) else { return }
        guard let cache = audioDiskCache else { return }
        isDeleting = true
        Task {
            defer { isDeleting = false }
            let cleared = await Task.detached(priority: .utility) { () -> Bool in
                do {
                    _ = try cache.clearKeys([key])
                    return true
                } catch {
                    return false
                }
            }.value
            guard cleared, !Task.isCancelled else {
                errorMessage = String(format: NeiroLocalization.string("%@ · %@"),
                                      snapshot?.tracks[hash]?.title ?? "",
                                      NeiroLocalization.string("删除"))
                return
            }
            store.removeTracks(workID: workID, hashes: [hash])
            readyHashes.remove(hash)
            retainedHashes.remove(hash)
            cachedBytesByHash[hash] = nil
            // 同步跨页进度源：磁盘条目已消失，就绪标记不得留在发布快照里。
            progressStore?.remove(keys: [key])
            errorMessage = nil
            // 磁盘清理与快照修剪均已确认：音轨清空时 store 连带移除作品快照，本页无内容即退回展柜。
            if store.snapshot(for: workID) == nil { dismissEmptiedWork() }
        }
    }

    /// 本作品已无任何已缓存音轨时返回父级展柜；只请求一次，重复请求不再下发。
    private func dismissEmptiedWork() {
        guard !hasRequestedEmptyDismiss else { return }
        hasRequestedEmptyDismiss = true
        dismiss()
    }
}
