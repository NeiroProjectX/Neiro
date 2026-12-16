import SwiftUI
import AVFoundation
import CryptoKit

// MARK: - 声海拾遗浮层卡片（F14）

/// 声海拾遗抽选状态。
enum BlindBoxPhase: Equatable {
    case loading
    case blindListening(remainingSeconds: Int)
    case revealed
    case error(String)
}

/// 声海拾遗浮层卡片：结合收听偏好从主站池抽选作品，支持 45 秒跳过片头的试听与翻牌揭晓。
@MainActor
struct BlindBoxFloatingCard: View {
    let api: AsmrAPI
    let onRevealAndPlay: (Work) -> Void
    let onDismiss: () -> Void

    @State private var phase: BlindBoxPhase = .loading
    @State private var candidateWork: Work?
    @State private var candidateTrack: TrackNode?
    @State private var candidateMatchScore: TasteMatchScore?
    @State private var previewPlayer: AVPlayer?
    @State private var timerTask: Task<Void, Never>?
    @State private var candidateTask: Task<Void, Never>?
    @State private var timeRemaining = previewSeconds
    @State private var isBuffering = true
    @State private var isSeekSettled = false
    @State private var playbackGeneration: UInt64 = 0
    @State private var hasTriggeredDismiss = false
    @State private var wasAudioPlayingBefore = false
    @State private var tempPlaybackURL: URL?
    @State private var isPulseAnimating = false
    @State private var isShowingDrawer = false

    @Environment(\.playbackPersistenceStore) private var store: PlaybackPersistenceStore?
    /// 共享音频磁盘缓存；缺失时退化为直接走网络资产。
    @Environment(\.audioDiskCache) private var audioDiskCache: AudioDiskCache?
    private let player = AudioPlayerService.shared

    private static let previewSeconds = 45
    private static let candidateProbeLimit = 12
    private static let candidateRoundLimit = 5
    /// 具备可用收听画像时，随心漫游仅保留契合度不低于 75% 的候选作品。
    static let strictMinimumMatchPercent = 75

    var body: some View {
        ZStack {
            if isShowingDrawer {
                FootprintsDrawerView(
                    api: api,
                    store: .shared,
                    onSelectForPreview: { work in
                        withAnimation(.easeInOut(duration: 0.22)) {
                            isShowingDrawer = false
                        }
                        previewWorkFromFootprints(work)
                    },
                    onSelectForReveal: { work in
                        withAnimation(.easeInOut(duration: 0.22)) {
                            isShowingDrawer = false
                        }
                        stopPreview()
                        onRevealAndPlay(work)
                        dismissOnce()
                    },
                    onClose: {
                        withAnimation(.easeInOut(duration: 0.22)) {
                            isShowingDrawer = false
                        }
                    }
                )
                .transition(.opacity)
            } else {
                VStack(spacing: 14) {
                    headerBar

                    switch phase {
                    case .loading:
                        loadingContent
                    case .blindListening:
                        blindListeningContent
                    case .revealed:
                        revealedContent
                    case .error(let msg):
                        errorContent(msg)
                    }
                }
                .padding(18)
                .frame(maxWidth: 348)
                .neiroPanelSurface(cornerRadius: NativePanelMetrics.cardCornerRadius)
                .transition(.opacity)
            }
        }
        .task {
            wasAudioPlayingBefore = player.isPlaying
            startCandidateLoading()
        }
        .onDisappear {
            cancelAndDismiss()
        }
    }

    private func cancelAndDismiss() {
        cancelAndDestroyPlayer()
        dismissOnce()
    }

    private func dismissOnce() {
        guard !hasTriggeredDismiss else { return }
        hasTriggeredDismiss = true
        onDismiss()
    }

    private var headerBar: some View {
        ZStack {
            Text(NeiroLocalization.string("随心漫游"))
                .font(.system(size: 17, weight: .bold))
                .foregroundStyle(NeiroTheme.textPrimary)

            HStack {
                Spacer()
                Button {
                    withAnimation(.easeInOut(duration: 0.22)) {
                        isShowingDrawer = true
                    }
                } label: {
                    Text(NeiroLocalization.string("历史"))
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(NeiroTheme.textPrimary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 4)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(NeiroLocalization.string("试听历史"))
            }
        }
        .frame(minHeight: 30)
    }

    /// 加载态：通透暗黑底板与流光微波动画。
    private var loadingContent: some View {
        VStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.black.opacity(0.35))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(NeiroTheme.hairline, lineWidth: 0.8)
                    )
                    .frame(height: 172)

                breathingPulseView
            }

            HStack(spacing: 12) {
                actionButton(title: NeiroLocalization.string("换一个"), isPrimary: false, disabled: true) {}
                actionButton(title: NeiroLocalization.string("揭晓并收听"), isPrimary: true, disabled: true) {}
            }
        }
    }

    /// 盲听态：大封面虚化做底 + 声波与 45s 倒计时。
    private var blindListeningContent: some View {
        VStack(spacing: 14) {
            ZStack {
                if let work = candidateWork {
                    RemoteImage(
                        url: api.coverURL(workId: work.id, type: "main"),
                        contentMode: .fill,
                        targetPointSize: CGSize(width: 400, height: 300)
                    )
                    .colorMultiply(Color(white: 0.80))
                    .frame(height: 172)
                    .frame(maxWidth: .infinity)
                    .blur(radius: 24)
                    .scaleEffect(1.18)
                    .overlay(
                        LinearGradient(
                            colors: [Color.black.opacity(0.40), Color.black.opacity(0.72)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .clipped()
                } else {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.black.opacity(0.35))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(NeiroTheme.hairline, lineWidth: 0.8)
                        )
                        .frame(height: 172)
                }

                if isBuffering {
                    breathingPulseView
                } else {
                    VStack(spacing: 10) {
                        NowPlayingWaveform(color: .white, barWidth: 4, spacing: 4, minHeight: 8, maxHeight: 34)
                            .frame(height: 34)

                        Text("\(timeRemaining)")
                            .font(.system(size: 34, weight: .bold, design: .monospaced))
                            .foregroundStyle(.white)
                    }
                }
            }
            .frame(height: 172)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

            HStack(spacing: 12) {
                actionButton(title: NeiroLocalization.string("换一个"), isPrimary: false) {
                    if let work = candidateWork {
                        FootprintsStore.shared.record(work: work)
                    }
                    startCandidateLoading()
                }
                actionButton(title: NeiroLocalization.string("揭晓并收听"), isPrimary: true) {
                    reveal()
                }
            }
        }
    }

    /// 听觉流光声波呼吸波纹组件
    private var breathingPulseView: some View {
        ZStack {
            Circle()
                .stroke(NeiroTheme.accentCrimson.opacity(0.45), lineWidth: 1.2)
                .frame(width: 72, height: 72)
                .scaleEffect(isPulseAnimating ? 1.25 : 0.85)
                .opacity(isPulseAnimating ? 0 : 0.75)

            Image(systemName: "sparkles")
                .font(.system(size: 26, weight: .bold))
                .foregroundStyle(Color.white)
                .shadow(color: NeiroTheme.accentCrimson.opacity(0.85), radius: 8)
        }
        .animation(.easeInOut(duration: 1.2).repeatForever(autoreverses: true), value: isPulseAnimating)
        .onAppear { isPulseAnimating = true }
    }

    /// 揭晓态：高清大图封面 + 整体压暗与高对比文字保护。
    private var revealedContent: some View {
        VStack(spacing: 14) {
            if let work = candidateWork {
                ZStack {
                    RemoteImage(url: api.coverURL(workId: work.id, type: "main"),
                                contentMode: .fill,
                                targetPointSize: CGSize(width: 624, height: 344))
                        .colorMultiply(Color(white: 0.80))
                        .frame(height: 172)
                        .frame(maxWidth: .infinity)
                        .clipped()

                    LinearGradient(
                        colors: [
                            Color.clear,
                            Color.black.opacity(0.35),
                            Color.black.opacity(0.80),
                            Color.black.opacity(0.95)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )

                    VStack(alignment: .leading, spacing: 5) {
                        Spacer(minLength: 0)
                        HStack(spacing: 6) {
                            Text(work.displayId)
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.9))

                            if let match = candidateMatchScore, match.percent > 0 {
                                HStack(spacing: 3) {
                                    Text(String(format: NeiroLocalization.string("契合 %lld%%"), match.percent))
                                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                                }
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(
                                    TasteMatchTierColor.color(for: match.percent),
                                    in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                                )
                            }
                        }

                        Text(work.title)
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.white)
                            .lineLimit(2)

                        let matchedDims = TasteDimension.allCases.filter { dim in
                            work.visibleTags.contains { TasteProfileScore.matches(dim, tagName: $0.name) }
                        }.prefix(3)
                        if !matchedDims.isEmpty {
                            HStack(spacing: 4) {
                                ForEach(Array(matchedDims), id: \.self) { dim in
                                    HStack(spacing: 3) {
                                        Circle().fill(dim.traditionalColor).frame(width: 4.5, height: 4.5)
                                        Text(dim.axisTitle)
                                            .font(.system(size: 9.5, weight: .bold))
                                            .foregroundStyle(.white)
                                    }
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 2)
                                    .background(Color.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                                }
                            }
                        }
                    }
                    .shadow(color: Color.black.opacity(0.65), radius: 3, x: 0, y: 1.5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                }
                .frame(height: 172)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                HStack(spacing: 12) {
                    actionButton(title: NeiroLocalization.string("再抽一次"), isPrimary: false) {
                        if let work = candidateWork {
                            FootprintsStore.shared.record(work: work)
                        }
                        startCandidateLoading()
                    }
                    actionButton(title: NeiroLocalization.string("进入作品"), isPrimary: true) {
                        if let work = candidateWork {
                            FootprintsStore.shared.record(work: work)
                        }
                        stopPreview()
                        onRevealAndPlay(work)
                        dismissOnce()
                    }
                }
            }
        }
    }

    /// 统一的动作按钮：主按钮品牌红实底白字、次按钮中性灰底，方形倒角。
    ///
    /// 禁用态**同时**换底色与前景色（对齐 `CompactPrimaryActionStyle` 的做法）：
    /// 只靠 `.opacity` 淡化会让禁用状态看起来仍像"淡一点的可用主按钮"，
    /// 用户会一直去点。
    private func actionButton(title: String, isPrimary: Bool, disabled: Bool = false,
                              action: @escaping () -> Void) -> some View {
        let fill = disabled
            ? NeiroTheme.surface.opacity(0.65)
            : (isPrimary ? NeiroTheme.accentCrimson : FloatingPanelTheme.secondaryActionFill)
        let foreground: Color = disabled
            ? NeiroTheme.textTertiary
            : (isPrimary ? .white : NeiroTheme.textPrimary)
        return Button(action: action) {
            Text(title)
                .font(.subheadline.weight(isPrimary ? .bold : .semibold))
                .foregroundStyle(foreground)
                .frame(maxWidth: .infinity)
                .frame(height: 40)
                .background(
                    RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous)
                        .fill(fill)
                )
                .overlay {
                    if !isPrimary || disabled {
                        RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous)
                            .strokeBorder(FloatingPanelTheme.separator, lineWidth: 0.6)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
    }

    private func errorContent(_ message: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 30))
                .foregroundStyle(NeiroTheme.accentCrimson)
            Text(message)
                .font(.footnote)
                .foregroundStyle(NeiroTheme.textSecondary)
                .multilineTextAlignment(.center)
            actionButton(title: NeiroLocalization.string("重试"), isPrimary: true) {
                startCandidateLoading()
            }
        }
        .frame(height: 200)
    }

    // MARK: - 盲盒抽选与屏蔽过滤

    private func startCandidateLoading() {
        cancelAndDestroyPlayer()
        candidateTask = Task { @MainActor in
            await pickRandomCandidate()
        }
    }

    private func cancelAndDestroyPlayer() {
        playbackGeneration &+= 1
        candidateTask?.cancel()
        candidateTask = nil
        timerTask?.cancel()
        timerTask = nil
        if let p = previewPlayer {
            p.currentItem?.cancelPendingSeeks()
            p.pause()
            previewPlayer = nil
        }
        if let temp = tempPlaybackURL {
            try? FileManager.default.removeItem(at: temp)
            tempPlaybackURL = nil
        }
    }

    private func pickRandomCandidate() async {
        phase = .loading
        candidateWork = nil
        candidateTrack = nil
        candidateMatchScore = nil
        timeRemaining = Self.previewSeconds
        isBuffering = true

        do {
            let recentSessions = (await store?.fetchRecentSessions(limit: 1000)) ?? []
            let weights = TasteProfileScore.weightedSecondsByWork(sessions: recentSessions, referenceDate: Date())
            let activeDays = TasteProfileScore.activeDaysByWork(sessions: recentSessions)
            let metadata = WorkMetadataSnapshotStore.shared.metadata(forWorkIDs: weights.keys)
            let circleScores = TasteProfileScore.circleScores(weightedSeconds: weights, metadata: metadata, activeDaysByWork: activeDays)
            let profileTags = TasteProfileScore.tagScores(
                weightedSeconds: weights,
                metadata: metadata,
                activeDaysByWork: activeDays
            )
            let profileContext = ProbeProfileContext(
                metadata: metadata,
                weights: weights,
                activeDays: activeDays,
                circleScores: circleScores,
                hasMatchableProfile: !weights.isEmpty && !profileTags.isEmpty
            )

            seedLoop: for _ in 0..<Self.candidateRoundLimit {
                let seed = Int.random(in: 1...999999)
                let response = try await api.getPublicRecommendation(page: 1, pageSize: 12, subtitle: 0, seed: seed)
                guard !Task.isCancelled else { return }

                // 排除外部音源与命中屏蔽规则的条目。
                let prefiltered = response.works
                    .filter { $0.sourceMount == nil && !BlocklistStore.shared.isBlocked($0) }
                    .shuffled()
                guard !prefiltered.isEmpty else { continue seedLoop }

                let batch = Array(prefiltered.prefix(Self.candidateProbeLimit))
                guard let hit = await Self.probeConcurrently(batch: batch, api: api, profile: profileContext) else {
                    continue seedLoop
                }

                guard !Task.isCancelled else { return }
                self.candidateWork = hit.work
                self.candidateTrack = hit.track
                self.candidateMatchScore = hit.matchScore
                startPreview(work: hit.work, trackNode: hit.track, streamURL: hit.streamURL)
                phase = .blindListening(remainingSeconds: Self.previewSeconds)
                return
            }

            guard !Task.isCancelled else { return }
            phase = .error(NeiroLocalization.string("暂无可用候选作品"))
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            phase = .error(NetworkErrorText.message(for: error))
        }
    }

    struct ProbeProfileContext: Sendable {
        let metadata: [WorkTasteMetadata]
        let weights: [Int: Double]
        let activeDays: [Int: Int]
        let circleScores: [TasteEntityScore]
        let hasMatchableProfile: Bool
    }

    /// 推荐条目是否缺少屏蔽复核所需的字段（标签与声优都空才算缺）。
    private static func needsMetadataCompletion(_ work: Work) -> Bool {
        let hasTags = !(work.tags?.tags ?? []).isEmpty
        let hasVas = !(work.vas ?? []).isEmpty
        return !hasTags && !hasVas
    }

    private static var tracksCache: [Int: [TrackNode]] = [:]

    private static func cachedTracks(id: Int, api: AsmrAPI) async -> [TrackNode]? {
        if let cached = tracksCache[id] { return cached }
        guard let nodes = try? await api.getTracks(id: id) else { return nil }
        tracksCache[id] = nodes
        if tracksCache.count > 32 {
            tracksCache.removeAll(keepingCapacity: true)
        }
        return nodes
    }

    /// 候选核验结果。
    struct BlindBoxProbeHit: Sendable {
        let work: Work
        let track: TrackNode
        let streamURL: URL
        let matchScore: TasteMatchScore
    }

    static func qualifiesForBlindBox(
        _ match: TasteMatchScore,
        hasMatchableProfile: Bool,
        minimumPercent: Int = strictMinimumMatchPercent
    ) -> Bool {
        guard hasMatchableProfile else { return true }
        return match.percent >= minimumPercent
    }

    static func rankAndFilterCandidates(
        _ scored: [(work: Work, match: TasteMatchScore)],
        hasMatchableProfile: Bool,
        minimumPercent: Int = strictMinimumMatchPercent
    ) -> [(work: Work, match: TasteMatchScore)] {
        scored
            .filter { qualifiesForBlindBox($0.match, hasMatchableProfile: hasMatchableProfile, minimumPercent: minimumPercent) }
            .sorted { lhs, rhs in
                lhs.match.percent > rhs.match.percent
            }
    }

    private static func probeConcurrently(batch: [Work], api: AsmrAPI, profile: ProbeProfileContext) async -> BlindBoxProbeHit? {
        let scored = await withTaskGroup(of: (work: Work, match: TasteMatchScore)?.self) { group in
            for candidate in batch {
                group.addTask { @MainActor in
                    await Self.evaluateCandidate(candidate, api: api, profile: profile)
                }
            }
            var collected: [(work: Work, match: TasteMatchScore)] = []
            for await item in group {
                if let item {
                    collected.append(item)
                }
            }
            return collected
        }
        guard !Task.isCancelled else { return nil }

        // 先筛选并按契合度降序排列，仅对达标作品按高分到低分依次探测可播音轨。
        let ranked = rankAndFilterCandidates(scored, hasMatchableProfile: profile.hasMatchableProfile)
        for item in ranked {
            guard !Task.isCancelled else { return nil }
            if let hit = await Self.resolvePlayableHit(work: item.work, match: item.match, api: api) {
                return hit
            }
        }
        return nil
    }

    private static func evaluateCandidate(
        _ candidate: Work,
        api: AsmrAPI,
        profile: ProbeProfileContext
    ) async -> (work: Work, match: TasteMatchScore)? {
        guard !Task.isCancelled else { return nil }

        var fullWork = candidate
        if needsMetadataCompletion(candidate) {
            fullWork = (try? await api.getWork(id: candidate.id)) ?? candidate
            guard !Task.isCancelled else { return nil }
        }

        // 推荐条目可能缺少完整元数据，此处用详情复核屏蔽词、屏蔽标签、社团与声优。
        if BlocklistStore.shared.isBlocked(fullWork) { return nil }

        // 契合度与收听记录画像联动（与详情页共用同一套样本与权重口径）。
        let match = TasteProfileScore.matchScore(
            for: fullWork,
            metadata: profile.metadata,
            weightedSeconds: profile.weights,
            activeDaysByWork: profile.activeDays,
            circleScores: profile.circleScores
        )
        guard qualifiesForBlindBox(match, hasMatchableProfile: profile.hasMatchableProfile) else {
            return nil
        }
        return (fullWork, match)
    }

    private static func resolvePlayableHit(work: Work, match: TasteMatchScore, api: AsmrAPI) async -> BlindBoxProbeHit? {
        guard let nodes = await cachedTracks(id: work.id, api: api) else { return nil }
        guard !Task.isCancelled else { return nil }

        let audioNodes = nodes.flatMap { $0.flattenAudio() }
        guard let trackNode = selectBestPreviewTrack(from: audioNodes),
              let hash = trackNode.hash else { return nil }

        let parts = hash.split(separator: "/")
        guard parts.count == 2 else { return nil }

        let streamURL = api.client.effectiveBaseURL
            .appendingPathComponent("api/media/stream")
            .appendingPathComponent(String(parts[0]))
            .appendingPathComponent(String(parts[1]))
        return BlindBoxProbeHit(work: work, track: trackNode, streamURL: streamURL, matchScore: match)
    }

    private nonisolated static func selectBestPreviewTrack(from nodes: [TrackNode]) -> TrackNode? {
        let validNodes = nodes.filter { $0.hash != nil }
        guard !validNodes.isEmpty else { return nil }

        func isLossy(_ node: TrackNode) -> Bool {
            let lower = node.title.lowercased()
            return lower.hasSuffix(".mp3") || lower.hasSuffix(".m4a") || lower.hasSuffix(".aac")
        }

        func isLossless(_ node: TrackNode) -> Bool {
            let lower = node.title.lowercased()
            return lower.hasSuffix(".wav") || lower.hasSuffix(".flac") || lower.hasSuffix(".alac")
        }

        let lossy = validNodes.filter { isLossy($0) }
        let nonLossless = validNodes.filter { !isLossless($0) }
        let pool = !lossy.isEmpty ? lossy : (!nonLossless.isEmpty ? nonLossless : validNodes)

        return pool.sorted { a, b in
            let aDurValid = (a.duration ?? 0) >= Double(previewSeconds)
            let bDurValid = (b.duration ?? 0) >= Double(previewSeconds)
            if aDurValid != bDurValid {
                return aDurValid && !bDurValid
            }
            let aSize = a.size ?? Int.max
            let bSize = b.size ?? Int.max
            return aSize < bSize
        }.first
    }

    /// 计算试听截取起点：跳过片头，同时保证片段两端保留缓冲余量。
    private static func calculatePreviewStart(duration: Double) -> Double {
        let previewDur = Double(previewSeconds)
        guard duration > previewDur else { return 0 }

        let minHeadBuffer = 15.0
        let minTailBuffer = 20.0
        let preferredSkip = 75.0

        if preferredSkip + previewDur + minTailBuffer <= duration {
            return preferredSkip
        }

        // 中等时长不足以跳过 75s 时前移起点，优先保住尾部缓冲；过短则居中截取。
        let availableHeadroom = duration - previewDur
        if availableHeadroom >= (minHeadBuffer + minTailBuffer) {
            return max(minHeadBuffer, duration - previewDur - minTailBuffer)
        } else {
            return max(0, (availableHeadroom / 2).rounded())
        }
    }

    private func resolvePlaybackAsset(for work: Work, trackNode: TrackNode, streamURL: URL) -> (AVURLAsset, URL?) {
        // 走共享缓存实例：自建实例与播放链路各持独立锁，会与同一目录的写入产生竞态。
        if let rawHash = trackNode.hash,
           let key = AudioCacheKey(workId: work.id, hash: rawHash),
           let cache = audioDiskCache,
           let localURL = try? cache.localPlaybackCopy(
               for: key,
               extensionHint: (trackNode.title as NSString).pathExtension) {
            return (AVURLAsset(url: localURL), localURL)
        }

        let remoteAsset = AVURLAsset(url: streamURL, options: [
            "AVURLAssetHTTPHeaderFieldsKey": [
                "Referer": "https://www.asmr.one/",
                "User-Agent": APIClient.browserUserAgent
            ]
        ])
        return (remoteAsset, nil)
    }

    private func startPreview(work: Work, trackNode: TrackNode, streamURL: URL) {
        guard !Task.isCancelled else { return }
        if wasAudioPlayingBefore {
            player.pause()
        }

        let (asset, tempURL) = resolvePlaybackAsset(for: work, trackNode: trackNode, streamURL: streamURL)
        guard !Task.isCancelled else {
            if let tempURL { try? FileManager.default.removeItem(at: tempURL) }
            return
        }
        self.tempPlaybackURL = tempURL

        let item = AVPlayerItem(asset: asset)
        let preview = AVPlayer(playerItem: item)
        preview.automaticallyWaitsToMinimizeStalling = false
        self.previewPlayer = preview
        self.isBuffering = true
        self.isSeekSettled = false
        self.timeRemaining = Self.previewSeconds

        guard !Task.isCancelled else {
            preview.pause()
            return
        }

        let generation = playbackGeneration
        let duration = trackNode.duration ?? 0
        let startSeconds = Self.calculatePreviewStart(duration: duration)
        if startSeconds > 0 {
            let targetTime = CMTime(seconds: startSeconds, preferredTimescale: 600)
            item.seek(to: targetTime,
                      toleranceBefore: CMTime(seconds: 2, preferredTimescale: 600),
                      toleranceAfter: CMTime(seconds: 2, preferredTimescale: 600)) { [weak preview] finished in
                Task { @MainActor in
                    guard self.playbackGeneration == generation, self.previewPlayer === preview else { return }
                    self.isSeekSettled = finished
                    preview?.play()
                }
            }
        } else {
            self.isSeekSettled = true
            preview.play()
        }

        startRealtimeCountdown(expectedStartSeconds: startSeconds)
    }

    private func startRealtimeCountdown(expectedStartSeconds: Double) {
        timerTask?.cancel()
        timerTask = Task { @MainActor in
            var accumulatedPlayNanos: UInt64 = 0
            var lastTimestamp = DispatchTime.now()

            while timeRemaining > 0 && !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 100_000_000)
                guard !Task.isCancelled else { break }

                let now = DispatchTime.now()
                let elapsedNanos = now.uptimeNanoseconds - lastTimestamp.uptimeNanoseconds
                lastTimestamp = now

                guard let p = previewPlayer else { continue }
                // 真实出声门禁：定位到位且时间开始实质推进时才扣减倒计时，避免网络缓冲静音期偷跑
                let currentTime = p.currentTime().seconds
                let hasRealAudio = isSeekSettled && p.timeControlStatus == .playing
                    && currentTime.isFinite && (currentTime >= max(0, expectedStartSeconds - 1.0))

                if hasRealAudio {
                    if isBuffering {
                        isBuffering = false
                    }
                    accumulatedPlayNanos += elapsedNanos
                    if accumulatedPlayNanos >= 1_000_000_000 {
                        let seconds = Int(accumulatedPlayNanos / 1_000_000_000)
                        accumulatedPlayNanos %= 1_000_000_000
                        timeRemaining = max(0, timeRemaining - seconds)
                        if timeRemaining <= 0 {
                            reveal()
                            break
                        }
                    }
                } else {
                    if !isBuffering && timeRemaining > 0 {
                        isBuffering = true
                    }
                }
            }
        }
    }

    private func reveal() {
        if let work = candidateWork {
            FootprintsStore.shared.record(work: work)
        }
        stopPreview()
        phase = .revealed
    }

    private func stopPreview() {
        cancelAndDestroyPlayer()
    }

    private func previewWorkFromFootprints(_ work: Work) {
        cancelAndDestroyPlayer()
        candidateTask = Task { @MainActor in
            phase = .loading
            candidateWork = work
            candidateTrack = nil
            candidateMatchScore = nil
            timeRemaining = Self.previewSeconds
            isBuffering = true

            var fullWork = work
            if Self.needsMetadataCompletion(work) {
                fullWork = (try? await api.getWork(id: work.id)) ?? work
                guard !Task.isCancelled else { return }
            }

            guard let nodes = await Self.cachedTracks(id: fullWork.id, api: api) else {
                phase = .error(NeiroLocalization.string("无法加载作品音轨"))
                return
            }
            guard !Task.isCancelled else { return }

            let audioNodes = nodes.flatMap { $0.flattenAudio() }
            guard let trackNode = Self.selectBestPreviewTrack(from: audioNodes),
                  let hash = trackNode.hash else {
                phase = .error(NeiroLocalization.string("暂无可用试听音轨"))
                return
            }

            let parts = hash.split(separator: "/")
            guard parts.count == 2 else {
                phase = .error(NeiroLocalization.string("音轨地址解析异常"))
                return
            }

            let streamURL = api.client.effectiveBaseURL
                .appendingPathComponent("api/media/stream")
                .appendingPathComponent(String(parts[0]))
                .appendingPathComponent(String(parts[1]))

            self.candidateWork = fullWork
            self.candidateTrack = trackNode
            self.candidateMatchScore = nil
            startPreview(work: fullWork, trackNode: trackNode, streamURL: streamURL)
            phase = .blindListening(remainingSeconds: Self.previewSeconds)
        }
    }
}
