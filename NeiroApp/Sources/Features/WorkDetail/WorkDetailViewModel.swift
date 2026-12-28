import Foundation
import Observation

enum ExternalDirectoryLoadState: Equatable {
    case idle
    case loading
    case loaded
    case failed(String)
}

/// 多版本作品切换状态（支持日文、简体中文、繁体中文与通用中文的任意多版本组合）。
struct WorkEditionsState: Equatable {
    enum EditionKind: Equatable, Hashable, CaseIterable {
        case japanese
        case simplifiedChinese
        case traditionalChinese
        case chinese

        /// 详情页切换条使用的本地化文案键。
        var localizationKey: String {
            switch self {
            case .japanese: return "日文"
            case .simplifiedChinese: return "简中"
            case .traditionalChinese: return "繁中"
            case .chinese: return "中文"
            }
        }
    }

    struct Item: Equatable, Identifiable {
        let kind: EditionKind
        let workID: Int

        var id: EditionKind { kind }
    }

    let items: [Item]
    let activeKind: EditionKind

    var activeWorkID: Int? {
        items.first(where: { $0.kind == activeKind })?.workID
    }
}

/// 缓存的作品多语言版本元数据，避免目标版本接口缺失反向关联时丢失切换入口。
struct KnownWorkEdition: Equatable, Sendable {
    let id: Int
    let lang: String
    let isOriginal: Bool
    let sourceId: String?
    let title: String
}

/// 加载作品详情与音轨，并将文件树转换为可播放音频轨道。
@Observable
@MainActor
final class WorkDetailViewModel {
    var work: Work?
    /// 列表传入的原始作品，详情加载前用于占位显示。
    let initialWork: Work
    var tracks: [TrackNode] = []
    var audioTracks: [AudioTrack] { locatedAudioTracks.map(\.track) }
    var isLoading: Bool = false
    var error: String? { currentFailure.map(NetworkErrorText.message(for:)) }
    var browserVerificationURL: URL? {
        guard let failure = currentFailure as? ExternalSourceError,
              case .browserVerificationRequired(let url) = failure else { return nil }
        return url
    }

    private var currentFailure: Error? { playbackFailure?.cause ?? loadFailure }

    /// 服务端已返回完整作品详情负载（区分剪贴板等途径构造的空壳占位）。
    private(set) var hasLoadedDetailPayload = false
    /// 最近一次主详情加载确认 404/410 未收录的作品 ID（避免切换版本失败误伤原作品）。
    private(set) var notFoundWorkID: Int?

    /// 服务端确认当前音源不存在该作品（HTTP 404 / 410），且无可用文件树。
    var isWorkNotFound: Bool {
        !isLoading && tracks.isEmpty && notFoundWorkID == activeWorkID && (loadFailure?.isWorkNotFoundAPIError == true)
    }

    /// 尚未拿到任何文件树且发生加载失败（含网络异常与 404）。
    var hasEmptyTreeLoadError: Bool {
        !isLoading && tracks.isEmpty && loadFailure != nil
    }

    /// 最近一次主详情加载是否失败，用于详情刷新失败时避免用旧数据覆盖列表。
    var hasLoadError: Bool {
        loadFailure != nil
    }

    private enum ErrorSource {
        case load
        case playback([Int])
    }
    private var loadFailure: Error?
    private var playbackFailure: (path: [Int], cause: Error)?

    private var loadGeneration: UInt64 = 0
    /// 是否已发起过加载；失败后不再随视图更新重复请求，避免对外部音源反复打点。
    private(set) var didAttemptLoad = false
    private(set) var activeWorkID: Int
    /// 在途切换目标 ID；请求成功前不改写 `activeWorkID`，避免失败后锁死重试。
    private var loadingTargetWorkID: Int?
    private(set) var knownEditions: [KnownWorkEdition] = []
    @ObservationIgnored private var expandedEditionHubIDs: Set<Int> = []
    @ObservationIgnored private var editionDiscoveryTask: Task<Void, Never>?
    /// 缓存的系列时间轴分组，避免在视图 `body` 内重复解析社团作品列表。
    private(set) var seriesTimelineGroup: SeriesTimelineGroup?
    var seriesTimelineNodes: [SeriesTimelineItem] { seriesTimelineGroup?.items ?? [] }
    /// 当前作品标题是否自带系列结构信号，供系列全量目录加载判定复用。
    private(set) var hasSeriesTitleSignal: Bool
    private struct SeriesTimelineCacheKey: Equatable {
        let workID: Int
        let workTitle: String
        let circleID: Int
        let candidateWorkIDs: [Int]
    }
    private var lastSeriesTimelineKey: SeriesTimelineCacheKey?
    private var seriesTimelineGeneration: UInt64 = 0
    @ObservationIgnored private var trackEnrichmentTask: Task<Void, Never>?
    @ObservationIgnored private var singleTrackChapterTask: Task<Void, Never>?
    private let api: AsmrAPI
    private let externalSources: ExternalSourceRegistry?
    private let snapshotStore: CatalogSnapshotStore?
    private let originRoute: APIOriginRoute?
    /// 富详情外部来源在首屏放行前等待音轨时长/体积补全的最大预算，超时后回退为后台补全。
    private let richEnrichmentTimeoutNanoseconds: UInt64
    /// 文件树路径与该路径对应的播放轨道。
    struct LocatedAudioTrack {
        let path: [Int]
        var track: AudioTrack
    }
    private var locatedAudioTracks: [LocatedAudioTrack] = []
    /// 空目录和失败都由请求结果决定，视图不得再从 children.isEmpty 推断加载状态。
    private(set) var directoryLoadStates: [[Int]: ExternalDirectoryLoadState] = [:]
    /// 标记来源是否为按需展开子目录的目录型来源。
    private(set) var loadsDirectoriesOnDemand = false

    init(work: Work,
         api: AsmrAPI,
         externalSources: ExternalSourceRegistry? = nil,
         originRoute: APIOriginRoute? = nil,
         richEnrichmentTimeoutNanoseconds: UInt64 = 2_500_000_000,
         snapshotStore: CatalogSnapshotStore? = .shared) {
        self.initialWork = work
        self.work = work
        self.activeWorkID = work.id
        self.hasSeriesTitleSignal = work.sourceMount == nil
            && SeriesTimelineExtractor.shouldLoadCircleCatalog(for: work.title)
        self.api = api
        self.externalSources = externalSources
        self.originRoute = originRoute
        self.richEnrichmentTimeoutNanoseconds = richEnrichmentTimeoutNanoseconds
        self.snapshotStore = snapshotStore
        mergeKnownEditions(for: work, reset: true)
    }

    deinit {
        editionDiscoveryTask?.cancel()
        trackEnrichmentTask?.cancel()
        singleTrackChapterTask?.cancel()
    }

    /// 取消并等待在途后台补全任务退出，避免宿主释放或会话失效前仍有异步探测残留。
    func cancelAndAwaitBackgroundTasks() async {
        let tasks = [editionDiscoveryTask, trackEnrichmentTask, singleTrackChapterTask]
        editionDiscoveryTask = nil
        trackEnrichmentTask = nil
        singleTrackChapterTask = nil
        for task in tasks { task?.cancel() }
        for task in tasks { await task?.value }
    }

    private enum EditionLanguage {
        case japanese
        case simplifiedChinese
        case traditionalChinese
        case chinese
        case other
        case unknown
    }

    private static let simplifiedLangTokens: Set<String> = [
        "hans", "cn", "sg", "chs", "sc"
    ]
    private static let traditionalLangTokens: Set<String> = [
        "hant", "tw", "hk", "mo", "cht", "tc"
    ]
    private static let chineseLangTokens: Set<String> = [
        "zh", "chi", "cn", "tw", "hk", "mo", "sg", "hans", "hant", "chinese", "zho", "cmn", "chs", "cht"
    ]
    private static let japaneseLangTokens: Set<String> = [
        "ja", "jp", "jpn", "japanese"
    ]

    /// 计算当前可用的多语言版本切换项（支持 日文/简中/繁中 三版本及仅有 简中/繁中 双中文组合）。
    var editionsState: WorkEditionsState? {
        guard !knownEditions.isEmpty else { return nil }
        let currentID = activeWorkID
        let classified = knownEditions.map { (edition: $0, language: Self.editionLanguage(for: $0)) }

        func pickCandidate(for language: EditionLanguage) -> KnownWorkEdition? {
            let matches = classified.filter { $0.language == language }.map(\.edition)
            guard !matches.isEmpty else { return nil }
            return matches.first(where: { $0.id == currentID })
                ?? (language == .japanese ? matches.first(where: \.isOriginal) : nil)
                ?? matches.first
        }

        let orderedKinds: [(kind: WorkEditionsState.EditionKind, language: EditionLanguage)] = [
            (.japanese, .japanese),
            (.simplifiedChinese, .simplifiedChinese),
            (.traditionalChinese, .traditionalChinese),
            (.chinese, .chinese)
        ]

        var items: [WorkEditionsState.Item] = []
        var usedIDs = Set<Int>()
        for entry in orderedKinds {
            guard let chosen = pickCandidate(for: entry.language),
                  usedIDs.insert(chosen.id).inserted else {
                continue
            }
            items.append(WorkEditionsState.Item(kind: entry.kind, workID: chosen.id))
        }

        guard items.count >= 2,
              let activeItem = items.first(where: { $0.workID == currentID }) else {
            return nil
        }

        return WorkEditionsState(items: items, activeKind: activeItem.kind)
    }

    private func mergeKnownEditions(for targetWork: Work, reset: Bool) {
        if reset {
            expandedEditionHubIDs.removeAll()
        }
        var orderedIDs: [Int] = []
        var byID: [Int: KnownWorkEdition] = [:]
        if !reset {
            for edition in knownEditions {
                orderedIDs.append(edition.id)
                byID[edition.id] = edition
            }
        }
        let remoteEditions = targetWork.otherLanguageEditions ?? []
        let summaryByWorkno: [String: String] = (targetWork.languageEditions ?? []).reduce(into: [:]) { map, entry in
            let workno = entry.workno.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            guard !workno.isEmpty else { return }
            let lang = entry.lang.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = entry.label.trimmingCharacters(in: .whitespacesAndNewlines)
            if !lang.isEmpty {
                map[workno] = lang
            } else if !label.isEmpty {
                map[workno] = label
            }
        }

        func enrichedLang(rawLang: String, sourceId: String?) -> String {
            let trimmed = rawLang.trimmingCharacters(in: .whitespacesAndNewlines)
            if let source = sourceId?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
               !source.isEmpty,
               let summaryLang = summaryByWorkno[source],
               !summaryLang.isEmpty,
               trimmed.isEmpty || !Self.hasExplicitScriptMarker(trimmed) {
                return summaryLang
            }
            return trimmed
        }

        for info in remoteEditions where info.id > 0 {
            let sourceId = info.sourceId.isEmpty ? nil : info.sourceId
            let resolvedInfoLang = enrichedLang(rawLang: info.lang, sourceId: sourceId)
            let incoming = KnownWorkEdition(
                id: info.id,
                lang: resolvedInfoLang,
                isOriginal: info.isOriginal,
                sourceId: sourceId,
                title: info.title
            )
            if let existing = byID[info.id] {
                let mergedLang = Self.preferMoreSpecificLang(incoming: incoming.lang, existing: existing.lang)
                let mergedOriginal = incoming.isOriginal || existing.isOriginal
                let mergedSourceId = incoming.sourceId ?? existing.sourceId
                let mergedTitle = incoming.title.isEmpty ? existing.title : incoming.title
                byID[info.id] = KnownWorkEdition(
                    id: info.id,
                    lang: mergedLang,
                    isOriginal: mergedOriginal,
                    sourceId: mergedSourceId,
                    title: mergedTitle
                )
            } else {
                orderedIDs.append(info.id)
                byID[info.id] = incoming
            }
        }

        // 仅在当前作品确实属于多版本组时才把自身登记进缓存，避免单版本作品误现切换条。
        if !byID.isEmpty, targetWork.id > 0 {
            if !remoteEditions.isEmpty || targetWork.translationInfo != nil {
                expandedEditionHubIDs.insert(targetWork.id)
            }
            let targetLang = targetWork.resolvedLanguageCode
            let otherHasOriginal = remoteEditions.contains(where: \.isOriginal)
            if let existing = byID[targetWork.id] {
                let mergedLang = Self.preferMoreSpecificLang(incoming: targetLang, existing: existing.lang)
                let mergedOriginal = targetWork.translationInfo?.isOriginal ?? existing.isOriginal
                let mergedSourceId = targetWork.sourceId ?? existing.sourceId
                let mergedTitle = targetWork.title.isEmpty ? existing.title : targetWork.title
                byID[targetWork.id] = KnownWorkEdition(
                    id: targetWork.id,
                    lang: mergedLang,
                    isOriginal: mergedOriginal,
                    sourceId: mergedSourceId,
                    title: mergedTitle
                )
            } else {
                let hasExplicitChinese = Self.looksChinese(
                    sourceId: targetWork.sourceId,
                    title: targetWork.title,
                    isOriginal: targetWork.translationInfo?.isOriginal ?? true
                )
                let inferredOriginal = targetWork.translationInfo?.isOriginal
                    ?? (!otherHasOriginal
                        && targetLang.isEmpty
                        && !hasExplicitChinese
                        && !Self.looksNonChineseForeign(sourceId: targetWork.sourceId, title: targetWork.title))
                orderedIDs.append(targetWork.id)
                byID[targetWork.id] = KnownWorkEdition(
                    id: targetWork.id,
                    lang: targetLang,
                    isOriginal: inferredOriginal,
                    sourceId: targetWork.sourceId,
                    title: targetWork.title
                )
            }
        }
        knownEditions = orderedIDs.compactMap { byID[$0] }
    }

    private static func preferMoreSpecificLang(incoming: String, existing: String) -> String {
        let trimmedIncoming = incoming.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedExisting = existing.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedIncoming.isEmpty { return trimmedExisting }
        if trimmedExisting.isEmpty { return trimmedIncoming }
        if hasExplicitScriptMarker(trimmedIncoming) { return trimmedIncoming }
        if hasExplicitScriptMarker(trimmedExisting) { return trimmedExisting }
        return trimmedIncoming
    }

    private static func hasExplicitScriptMarker(_ rawLang: String) -> Bool {
        let lower = rawLang.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let tokens = lower.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        return tokens.contains(where: { simplifiedLangTokens.contains($0) || traditionalLangTokens.contains($0) })
            || lower.contains("简体") || lower.contains("簡体") || lower.contains("简中") || lower.contains("簡中")
            || lower.contains("繁体") || lower.contains("繁體") || lower.contains("繁中")
    }

    private static func chineseScriptKind(sourceId: String?, title: String) -> EditionLanguage? {
        if let lowerId = sourceId?.lowercased() {
            if lowerId.hasSuffix("_cn") || lowerId.hasSuffix("_hans") || lowerId.hasSuffix("_sc") {
                return .simplifiedChinese
            }
            if lowerId.hasSuffix("_tw") || lowerId.hasSuffix("_hk") || lowerId.hasSuffix("_hant") || lowerId.hasSuffix("_tc") {
                return .traditionalChinese
            }
        }
        let lowerTitle = title.lowercased()
        let simplifiedMarkers = ["简体中文", "簡体中文", "简体版", "簡体版", "简体", "簡体", "简中", "簡中", "[chs]", "【chs】", "(chs)", "[sc]", "【sc】", "(sc)"]
        let traditionalMarkers = ["繁體中文", "繁体中文", "繁體版", "繁体版", "繁體", "繁体", "繁中", "[cht]", "【cht】", "(cht)", "[tc]", "【tc】", "(tc)"]
        let hasSimplified = simplifiedMarkers.contains { lowerTitle.contains($0) }
        let hasTraditional = traditionalMarkers.contains { lowerTitle.contains($0) }
        if hasSimplified && !hasTraditional {
            return .simplifiedChinese
        }
        if hasTraditional && !hasSimplified {
            return .traditionalChinese
        }
        return nil
    }

    private static func editionLanguage(for edition: KnownWorkEdition) -> EditionLanguage {
        let trimmedLang = edition.lang.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedLang.isEmpty {
            let lower = trimmedLang.lowercased()
            let tokens = lower.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
            if tokens.contains(where: { simplifiedLangTokens.contains($0) })
                || lower.contains("简体") || lower.contains("簡体") || lower.contains("简中") || lower.contains("簡中") {
                return .simplifiedChinese
            }
            if tokens.contains(where: { traditionalLangTokens.contains($0) })
                || lower.contains("繁体") || lower.contains("繁體") || lower.contains("繁中") {
                return .traditionalChinese
            }
            if tokens.contains(where: { chineseLangTokens.contains($0) })
                || lower.contains("中文") || lower.contains("漢語") || lower.contains("汉语") {
                return chineseScriptKind(sourceId: edition.sourceId, title: edition.title) ?? .chinese
            }
            if tokens.contains(where: { japaneseLangTokens.contains($0) })
                || lower.contains("日文") || lower.contains("日语") || lower.contains("日本語") {
                return .japanese
            }
            return .other
        }
        if let explicitScript = chineseScriptKind(sourceId: edition.sourceId, title: edition.title) {
            return explicitScript
        }
        if looksChinese(sourceId: edition.sourceId, title: edition.title, isOriginal: edition.isOriginal) {
            return .chinese
        }
        if looksNonChineseForeign(sourceId: edition.sourceId, title: edition.title) {
            return .other
        }
        if edition.isOriginal {
            return .japanese
        }
        return .unknown
    }

    private static func looksChinese(sourceId: String?, title: String, isOriginal: Bool) -> Bool {
        if let lowerId = sourceId?.lowercased(),
           lowerId.hasSuffix("_zh") || lowerId.hasSuffix("_cn")
            || lowerId.hasSuffix("_tw") || lowerId.hasSuffix("_hk") {
            return true
        }
        let lowerTitle = title.lowercased()
        let markers = ["中文", "简中", "簡中", "繁中", "汉化", "漢化", "中译", "中譯", "简体", "簡体", "繁体", "繁體"]
        if markers.contains(where: { lowerTitle.contains($0) }) {
            return true
        }
        guard !isOriginal else { return false }
        var hasCJK = false
        for scalar in title.unicodeScalars {
            let v = scalar.value
            if (0x3040...0x309F).contains(v) || (0x30A0...0x30FF).contains(v)
                || (0xAC00...0xD7AF).contains(v) || (0x1100...0x11FF).contains(v)
                || (0x3130...0x318F).contains(v) {
                return false
            }
            if (0x4E00...0x9FFF).contains(v) {
                hasCJK = true
            }
        }
        return hasCJK
    }

    private static func looksNonChineseForeign(sourceId: String?, title: String) -> Bool {
        if let lowerId = sourceId?.lowercased(),
           lowerId.hasSuffix("_en") || lowerId.hasSuffix("_eng")
            || lowerId.hasSuffix("_kr") || lowerId.hasSuffix("_ko") {
            return true
        }
        let lowerTitle = title.lowercased()
        let markers = ["english", "[en]", "【en】", "(en)", "英文版", "【英文", "한국어", "korean", "韩文版", "韓文版"]
        if markers.contains(where: { lowerTitle.contains($0) }) {
            return true
        }
        return title.unicodeScalars.contains { scalar in
            let v = scalar.value
            return (0xAC00...0xD7AF).contains(v) || (0x1100...0x11FF).contains(v) || (0x3130...0x318F).contains(v)
        }
    }

    /// 后台提取并缓存当前作品的系列时间轴，仅在作品或社团候选集合变化时重算。
    func refreshSeriesTimeline(currentWork: Work, circleWorks: [Work], enabled: Bool) async {
        guard enabled, currentWork.sourceMount == nil,
              let circleID = currentWork.circleId, circleID > 0 else {
            seriesTimelineGeneration &+= 1
            lastSeriesTimelineKey = nil
            seriesTimelineGroup = nil
            return
        }
        let key = SeriesTimelineCacheKey(
            workID: currentWork.id,
            workTitle: currentWork.title,
            circleID: circleID,
            candidateWorkIDs: circleWorks.map(\.id)
        )
        if key == lastSeriesTimelineKey { return }
        if lastSeriesTimelineKey?.circleID != circleID {
            seriesTimelineGroup = nil
        }
        if circleWorks.isEmpty {
            seriesTimelineGeneration &+= 1
            lastSeriesTimelineKey = key
            seriesTimelineGroup = nil
            return
        }
        seriesTimelineGeneration &+= 1
        let generation = seriesTimelineGeneration
        let extractTask = Task.detached(priority: .userInitiated) {
            SeriesTimelineExtractor.extract(currentWork: currentWork, circleWorks: circleWorks)
        }
        let extracted = await withTaskCancellationHandler {
            await extractTask.value
        } onCancel: {
            extractTask.cancel()
        }
        guard generation == seriesTimelineGeneration, !Task.isCancelled else { return }
        lastSeriesTimelineKey = key
        seriesTimelineGroup = extracted
    }

    /// 并行加载详情与文件树；请求可独立选择镜像。
    /// 捕获本次加载的 base URL，防止测速刷新改变封面、音频和字幕的回退地址。
    /// 外源作品改由 provider 提供详情与文件树，不发起任何 asmr.one 请求。
    func load(refreshSource: Bool = false) async {
        trackEnrichmentTask?.cancel()
        trackEnrichmentTask = nil
        singleTrackChapterTask?.cancel()
        singleTrackChapterTask = nil
        editionDiscoveryTask?.cancel()
        editionDiscoveryTask = nil
        loadingTargetWorkID = nil
        loadGeneration &+= 1
        directoryLoadStates.removeAll()
        // 主站文件树一次给全；只有外源分支会在拿到树之后重新判定。
        loadsDirectoriesOnDemand = false
        didAttemptLoad = true
        let generation = loadGeneration
        defer {
            if generation == loadGeneration { isLoading = false }
        }
        isLoading = true
        loadFailure = nil
        playbackFailure = nil
        notFoundWorkID = nil
        if (work ?? initialWork).isLocalImported {
            await loadLocalImportedWork(generation: generation, refreshSource: refreshSource)
            return
        }
        if let mount = initialWork.sourceMount {
            await loadExternalWork(mount, generation: generation, refreshSource: refreshSource)
            return
        }
        let targetID = activeWorkID
        let operationBaseURL = api.client.effectiveBaseURL(for: originRoute)
        let detailSnapshotKey = CatalogSnapshotStore.WorkDetailKey(
            scopeKey: CatalogSnapshotStore.scopeKey(for: api.client, originRoute: originRoute),
            workID: targetID
        )
        if !refreshSource,
           targetID > 0,
           let cached = snapshotStore?.workDetailSnapshot(for: detailSnapshotKey) {
            applyServerWorkPayload(
                detailedWork: cached.work,
                trackNodes: cached.tracks,
                targetID: targetID,
                operationBaseURL: operationBaseURL,
                resetKnownEditions: false
            )
        }
        async let workResp = api.getWork(id: targetID, originRoute: originRoute, ignoresLocalCache: refreshSource)
        async let tracksResp = api.getTracks(id: targetID, originRoute: originRoute, ignoresLocalCache: refreshSource)
        do {
            let (detailedWork, trackNodes) = try await (workResp, tracksResp)
            guard generation == loadGeneration, !Task.isCancelled else { return }
            applyServerWorkPayload(
                detailedWork: detailedWork,
                trackNodes: trackNodes,
                targetID: targetID,
                operationBaseURL: operationBaseURL,
                resetKnownEditions: false
            )
            snapshotStore?.saveWorkDetailSnapshot(work: detailedWork, tracks: trackNodes, for: detailSnapshotKey)
            launchEditionDiscoveryIfNeeded(generation: generation)
        } catch {
            guard generation == loadGeneration, !Task.isCancelled else { return }
            if error.isWorkNotFoundAPIError {
                snapshotStore?.removeWorkSnapshots(workID: targetID, scopeKey: detailSnapshotKey.scopeKey)
                let deletedAPI = api
                let deletedRoute = originRoute
                Task { @MainActor in
                    await AudioPlayerService.shared.purgeDeletedServerWork(
                        workID: targetID,
                        api: deletedAPI,
                        originRoute: deletedRoute
                    )
                }
                self.notFoundWorkID = targetID
                self.hasLoadedDetailPayload = false
                self.tracks = []
                self.locatedAudioTracks = []
            }
            reportError(error, from: .load)
        }
    }

    func applyRematchedLocalRecord(_ record: LocalWorkRecord) {
        loadGeneration &+= 1
        activeWorkID = record.effectiveWorkID
        applyLoadedLocalRecord(record)
        isLoading = false
    }

    private func loadLocalImportedWork(generation: UInt64, refreshSource: Bool) async {
        let targetID = activeWorkID
        let record: LocalWorkRecord? = if refreshSource {
            await LocalAudioLibraryStore.shared.refreshWork(workID: targetID)
        } else {
            LocalAudioLibraryStore.shared.record(forWorkID: targetID)
        }
        guard isCurrentLoad(generation), !Task.isCancelled else { return }
        guard let record else {
            reportError(CocoaError(.fileNoSuchFile), from: .load)
            return
        }
        applyLoadedLocalRecord(record)
    }

    private func applyLoadedLocalRecord(_ record: LocalWorkRecord) {
        let store = LocalAudioLibraryStore.shared
        guard let worksRoot = store.worksDirectoryURL else {
            reportError(CocoaError(.fileNoSuchFile), from: .load)
            return
        }
        let nodes = record.toTrackNodes(worksRootURL: worksRoot)
        self.work = record.toWork()
        self.tracks = nodes
        self.directoryLoadStates = Self.initialDirectoryStates(in: nodes, lazy: false)
        self.locatedAudioTracks = buildLocalAudioTracks(from: nodes, record: record, worksRootURL: worksRoot)
        self.loadFailure = nil
        self.playbackFailure = nil
    }

    func buildLocalAudioTracks(from nodes: [TrackNode],
                               record: LocalWorkRecord,
                               worksRootURL: URL) -> [LocatedAudioTrack] {
        let artwork = record.preferredArtworkURLString(worksRootURL: worksRootURL)
        let leaves = locatedLeaves(in: nodes)
        let subtitles = leaves.filter { isSubtitleCandidate($0) }
        let subtitleByID = Dictionary(uniqueKeysWithValues: subtitles.map { ($0.id, $0.node) })
        let candidates = subtitles.map {
            SubtitlePathCandidate(id: $0.id, path: $0.names, scopeID: $0.duplicateScopeID)
        }
        let voiceActors = record.voiceActors.isEmpty ? nil : record.voiceActors
        return leaves.filter { $0.node.isAudio }.compactMap { leaf in
            let matchedID = SubtitleMatching.automaticMatch(
                audioPath: leaf.names,
                candidates: candidates,
                audioScopeID: leaf.duplicateScopeID
            )
            let lyric = matchedID.flatMap { subtitleByID[$0]?.mediaStreamUrl }
            let rawPath = leaf.node.mediaStreamUrl.flatMap { URL(string: $0)?.path }
            guard let rawPath, !rawPath.isEmpty else { return nil }
            let context = leaf.hasStableContext
                ? SubtitleTrackContext(
                    catalogueID: "local",
                    workID: record.effectiveWorkID,
                    sourceID: record.rjCode,
                    relativePath: leaf.names,
                    trackHash: leaf.node.hash,
                    duration: leaf.node.duration,
                    scopeDisambiguator: leaf.scopeDisambiguator
                )
                : nil
            guard let track = AudioTrack.localImported(
                from: leaf.node,
                sourcePath: rawPath,
                workId: record.effectiveWorkID,
                sourceId: record.rjCode,
                artworkUrl: artwork,
                lyricUrl: lyric,
                workTitle: record.title,
                circleName: record.circleName,
                subtitleContext: context,
                voiceActors: voiceActors
            ) else {
                return nil
            }
            return LocatedAudioTrack(path: leaf.path, track: track)
        }
    }

    /// 切换并加载同一作品的其他语言版本，保留原有版本列表以防反向关联缺失。
    @discardableResult
    func loadEdition(id: Int) async -> Bool {
        await switchWork(to: id, isSeriesSwitch: false)
    }

    /// 切换到系列中的另一部作品，清空上一部作品的多语言版本缓存。
    @discardableResult
    func loadSeriesWork(id: Int) async -> Bool {
        await switchWork(to: id, isSeriesSwitch: true)
    }

    func cancelBackgroundEnrichment() {
        trackEnrichmentTask?.cancel()
        trackEnrichmentTask = nil
        singleTrackChapterTask?.cancel()
        singleTrackChapterTask = nil
        editionDiscoveryTask?.cancel()
        editionDiscoveryTask = nil
    }

    /// 补充拉取关联原版节点的多译本信息，解决「简中 <-> 日文 <-> 繁中」单向间接关联在首屏漏掉第三版本的问题。
    func discoverLinkedEditionsIfNeeded(force: Bool = false) async {
        guard force || UserDefaults.standard.bool(forKey: "mergeWorkMultiEditions"),
              !APIClient.isPureOfflineMode,
              let currentWork = work,
              currentWork.sourceMount == nil,
              !currentWork.isLocalImported else {
            return
        }
        let candidateID = knownEditions.first(where: { $0.isOriginal && $0.id != activeWorkID && !expandedEditionHubIDs.contains($0.id) })?.id
            ?? knownEditions.first(where: { $0.id != activeWorkID && !expandedEditionHubIDs.contains($0.id) })?.id
        guard let hubID = candidateID else { return }
        expandedEditionHubIDs.insert(hubID)
        let generation = loadGeneration
        guard let hubWork = try? await api.getWork(id: hubID, originRoute: originRoute),
              generation == loadGeneration,
              !Task.isCancelled else {
            return
        }
        mergeKnownEditions(for: hubWork, reset: false)
    }

    private func launchEditionDiscoveryIfNeeded(generation: UInt64) {
        editionDiscoveryTask?.cancel()
        editionDiscoveryTask = Task { [weak self] in
            guard let self, generation == self.loadGeneration, !Task.isCancelled else { return }
            await self.discoverLinkedEditionsIfNeeded()
        }
    }

    private func switchWork(to id: Int, isSeriesSwitch: Bool) async -> Bool {
        guard activeWorkID != id, loadingTargetWorkID != id else { return false }
        trackEnrichmentTask?.cancel()
        trackEnrichmentTask = nil
        singleTrackChapterTask?.cancel()
        singleTrackChapterTask = nil
        editionDiscoveryTask?.cancel()
        editionDiscoveryTask = nil
        loadingTargetWorkID = id
        loadGeneration &+= 1
        didAttemptLoad = true
        let generation = loadGeneration
        defer {
            if generation == loadGeneration {
                isLoading = false
                loadingTargetWorkID = nil
            }
        }
        isLoading = true
        loadFailure = nil
        playbackFailure = nil
        let operationBaseURL = api.client.effectiveBaseURL(for: originRoute)
        let detailSnapshotKey = CatalogSnapshotStore.WorkDetailKey(
            scopeKey: CatalogSnapshotStore.scopeKey(for: api.client, originRoute: originRoute),
            workID: id
        )
        async let workResp = api.getWork(id: id, originRoute: originRoute, ignoresLocalCache: false)
        async let tracksResp = api.getTracks(id: id, originRoute: originRoute, ignoresLocalCache: false)
        do {
            let (detailedWork, trackNodes) = try await (workResp, tracksResp)
            guard generation == loadGeneration, !Task.isCancelled else { return false }
            if !isSeriesSwitch, let previousWork = self.work {
                mergeKnownEditions(for: previousWork, reset: false)
            }
            activeWorkID = id
            applyServerWorkPayload(
                detailedWork: detailedWork,
                trackNodes: trackNodes,
                targetID: id,
                operationBaseURL: operationBaseURL,
                resetKnownEditions: isSeriesSwitch
            )
            snapshotStore?.saveWorkDetailSnapshot(work: detailedWork, tracks: trackNodes, for: detailSnapshotKey)
            if !isSeriesSwitch {
                launchEditionDiscoveryIfNeeded(generation: generation)
            }
            return true
        } catch {
            guard generation == loadGeneration, !Task.isCancelled else { return false }
            if error.isWorkNotFoundAPIError {
                snapshotStore?.removeWorkSnapshots(workID: id, scopeKey: detailSnapshotKey.scopeKey)
                let deletedAPI = api
                let deletedRoute = originRoute
                Task { @MainActor in
                    await AudioPlayerService.shared.purgeDeletedServerWork(
                        workID: id,
                        api: deletedAPI,
                        originRoute: deletedRoute
                    )
                }
            }
            reportError(error, from: .load)
            return false
        }
    }

    private func applyServerWorkPayload(
        detailedWork: Work,
        trackNodes: [TrackNode],
        targetID: Int,
        operationBaseURL: URL,
        resetKnownEditions: Bool
    ) {
        mergeKnownEditions(for: detailedWork, reset: resetKnownEditions)
        self.work = detailedWork
        self.notFoundWorkID = nil
        self.hasLoadedDetailPayload = true
        self.hasSeriesTitleSignal = SeriesTimelineExtractor.shouldLoadCircleCatalog(for: detailedWork.title)
        self.tracks = trackNodes
        self.loadsDirectoriesOnDemand = false
        self.directoryLoadStates = Self.initialDirectoryStates(in: trackNodes, lazy: false)
        let fallbackWork = (targetID == initialWork.id) ? initialWork : nil
        let resolvedSourceId = normalizeSourceId(detailedWork.sourceId)
            ?? normalizeSourceId(fallbackWork?.sourceId)
            ?? (detailedWork.hasRealRJ ? detailedWork.displayId : (fallbackWork?.hasRealRJ == true ? fallbackWork?.displayId : nil))
        let resolvedWorkTitle = (detailedWork.title.isEmpty ? nil : detailedWork.title)
            ?? (fallbackWork?.title.isEmpty == false ? fallbackWork?.title : nil)
        let resolvedCircleName = (detailedWork.circleTitle.isEmpty ? nil : detailedWork.circleTitle)
            ?? (fallbackWork?.circleTitle.isEmpty == false ? fallbackWork?.circleTitle : nil)
        let resolvedVoiceActors = AudioTrack.normalizedVoiceActors(from: detailedWork.vas)
            ?? AudioTrack.normalizedVoiceActors(from: fallbackWork?.vas)
        let hasCatalogMetadata = detailedWork.hasStructuredCatalogMetadata
            || (fallbackWork?.hasStructuredCatalogMetadata == true)
        self.locatedAudioTracks = buildAudioTracks(
            from: trackNodes,
            targetWorkID: targetID,
            sourceId: resolvedSourceId,
            workTitle: resolvedWorkTitle,
            circleName: resolvedCircleName,
            voiceActors: resolvedVoiceActors,
            operationBaseURL: operationBaseURL,
            hasFormalCatalogMetadata: hasCatalogMetadata
        )
    }

    private func normalizeSourceId(_ raw: String?) -> String? {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmed?.isEmpty == false) ? trimmed : nil
    }

    // MARK: - 外部音源

    /// 外源作品的详情与文件树都来自 provider；失败只报错，不回退 asmr.one。
    private func loadExternalWork(_ mount: SourceMountIdentity, generation: UInt64,
                                  refreshSource: Bool) async {
        guard let registry = externalSources,
              let provider = registry.provider(for: mount) else {
            reportError(ExternalSourceError.providerUnavailable, from: .load)
            return
        }
        if refreshSource {
            await provider.invalidateDirectoryCache()
            if let rj = mount.catalogRJ {
                await ExternalDLsiteMetadataClient.shared.invalidateCache(forKeys: [rj])
                if let rjID = SingleTrackChapterAligner.numericRJID(from: rj) {
                    await SingleTrackChapterCatalogCache.shared.invalidate(rjID: rjID)
                }
            }
        }
        guard isCurrentLoad(generation) else { return }
        if ExternalSourceID.usesRichCatalogPresentation(providerID: provider.descriptor.providerID) {
            await loadRichExternalWork(mount: mount, provider: provider, registry: registry, generation: generation)
            return
        }
        let ref = SourceWorkRef(descriptor: provider.descriptor, rawWorkKey: mount.rawWorkKey)
        async let workResp = provider.fetchWork(ref: ref)
        async let tracksResp = provider.fetchTracks(ref: ref)
        var loadedNodes: [TrackNode]?
        do {
            let nodes = try await tracksResp
            guard isCurrentLoad(generation) else { return }
            guard let stampedWork = registry.stampLocalID(initialWork, mount: mount) else {
                throw ExternalSourceError.identityAllocationFailed
            }
            applyLoadedExternalTracks(nodes: nodes, baseWork: stampedWork, mount: mount, descriptor: provider.descriptor)
            loadedNodes = nodes
        } catch {
            guard isCurrentLoad(generation) else { return }
            if let extErr = error as? ExternalSourceError, extErr == .workNotFound {
                ExternalPersonalLibraryStore.shared.markWebWorkRemoved(identityKey: mount.identityKey)
            }
            reportError(error, from: .load)
            if browserVerificationURL != nil, let rj = mount.catalogRJ {
                await enrichExternalWorkFromDLsite(rj: rj, mount: mount, generation: generation)
            }
        }
        guard isCurrentLoad(generation) else { return }
        isLoading = false
        do {
            let fetchedWork = try await workResp
            guard isCurrentLoad(generation) else { return }
            guard let stampedWork = registry.stampLocalID(fetchedWork, mount: mount) else {
                throw ExternalSourceError.identityAllocationFailed
            }
            let withDuration = Self.withSummedDuration(from: self.tracks, onto: stampedWork)
            self.work = Self.preservingResolvedChapters(from: self.work, into: withDuration)
            ExternalPersonalLibraryStore.shared.clearWebWorkRemoved(identityKey: mount.identityKey, updatedWork: stampedWork)
        } catch {
            guard isCurrentLoad(generation) else { return }
            if loadFailure == nil {
                reportError(error, from: .load)
            }
        }
        // 等首屏目录与元数据请求都收敛后再派发后台时长补全，避免首屏返回前抢占网络。
        guard let loadedNodes, isCurrentLoad(generation) else { return }
        if Self.needsExternalTrackEnrichment(in: loadedNodes) {
            launchTrackEnrichment(nodes: loadedNodes, ref: ref, mount: mount,
                                  descriptor: provider.descriptor, provider: provider,
                                  generation: generation)
        } else {
            launchSingleTrackChapterResolutionIfNeeded(
                nodes: loadedNodes, ref: ref, mount: mount, provider: provider, generation: generation
            )
        }
    }

    /// 富详情外部来源同步等待详情元数据、文件列表与有预算的音轨信息补全，再一次性揭开骨架。
    private func loadRichExternalWork(mount: SourceMountIdentity,
                                      provider: any ExternalSourceProvider,
                                      registry: ExternalSourceRegistry,
                                      generation: UInt64) async {
        let ref = SourceWorkRef(descriptor: provider.descriptor, rawWorkKey: mount.rawWorkKey)
        async let workResp = provider.fetchWork(ref: ref)
        async let tracksResp = provider.fetchTracks(ref: ref)

        let fetchedWork: Work?
        var workError: Error?
        do {
            fetchedWork = try await workResp
        } catch {
            fetchedWork = nil
            workError = error
        }

        let fetchedNodes: [TrackNode]?
        var tracksError: Error?
        do {
            fetchedNodes = try await tracksResp
        } catch {
            fetchedNodes = nil
            tracksError = error
        }

        guard isCurrentLoad(generation) else { return }
        guard let stampedWork = registry.stampLocalID(fetchedWork ?? initialWork, mount: mount) else {
            reportError(ExternalSourceError.identityAllocationFailed, from: .load)
            isLoading = false
            return
        }

        if let nodes = fetchedNodes {
            if Self.needsExternalTrackEnrichment(in: nodes) {
                await enrichTracksWithinBudget(
                    nodes: nodes,
                    ref: ref,
                    baseWork: stampedWork,
                    mount: mount,
                    descriptor: provider.descriptor,
                    provider: provider,
                    generation: generation
                )
            } else {
                applyLoadedExternalTracks(nodes: nodes, baseWork: stampedWork, mount: mount, descriptor: provider.descriptor)
                launchSingleTrackChapterResolutionIfNeeded(
                    nodes: nodes, ref: ref, mount: mount, provider: provider, generation: generation
                )
            }
        } else {
            self.work = stampedWork
            if fetchedWork != nil {
                ExternalPersonalLibraryStore.shared.clearWebWorkRemoved(identityKey: mount.identityKey, updatedWork: stampedWork)
            }
        }

        guard isCurrentLoad(generation) else { return }
        if let tracksError {
            if let extErr = tracksError as? ExternalSourceError, extErr == .workNotFound {
                ExternalPersonalLibraryStore.shared.markWebWorkRemoved(identityKey: mount.identityKey)
            }
            reportError(tracksError, from: .load)
        } else if let workError, loadFailure == nil {
            if let extErr = workError as? ExternalSourceError, extErr == .workNotFound {
                ExternalPersonalLibraryStore.shared.markWebWorkRemoved(identityKey: mount.identityKey)
            }
            reportError(workError, from: .load)
        }
        if browserVerificationURL != nil, let rj = (self.work?.sourceMount?.catalogRJ ?? mount.catalogRJ) {
            await enrichExternalWorkFromDLsite(rj: rj, mount: mount, generation: generation)
        }
        isLoading = false
    }

    /// CF 未过盾时，若作品具备标准 RJ 号，安全通过 DLsite 补齐封面与核心资料并同步至本机外源账本（不改写源站归属）。
    private func enrichExternalWorkFromDLsite(rj: String, mount: SourceMountIdentity, generation: UInt64) async {
        guard let normalized = ExternalRJPattern.normalizedCatalogCode(rj) else { return }
        guard let product = try? await ExternalDLsiteMetadataClient.shared.richProduct(for: normalized) else { return }
        guard isCurrentLoad(generation), !Task.isCancelled else { return }
        let base = self.work ?? initialWork
        let enrichedCover = (mount.coverURL?.absoluteString ?? base.sourceMount?.coverURL?.absoluteString) ?? product.imageMainURL
        let updatedMount = SourceMountIdentity(
            providerID: mount.providerID,
            instanceID: mount.instanceID,
            rawWorkKey: mount.rawWorkKey,
            catalogRJ: normalized,
            sourcePageURL: base.sourceMount?.sourcePageURL ?? mount.sourcePageURL,
            coverURL: enrichedCover.flatMap(URL.init(string:)),
            displayTitle: (base.title.isEmpty || base.title == normalized) ? (product.workName ?? base.title) : base.title,
            sourceBadge: mount.sourceBadge
        )
        let oldMeta = base.externalMetadata ?? ExternalWorkMetadata()
        let vas = oldMeta.voiceActors.isEmpty
            ? (product.creaters?.voiceBy?.compactMap(\.name).filter { !$0.isEmpty } ?? [])
            : oldMeta.voiceActors
        let genres = oldMeta.genres.isEmpty
            ? (product.genres?.compactMap(\.name).filter { !$0.isEmpty } ?? [])
            : oldMeta.genres
        let circle = oldMeta.circleName ?? product.makerName
        let rating = oldMeta.rating ?? product.rateAverage2dp ?? product.rateAverage
        let age = oldMeta.ageRating ?? product.ageCategoryString
        let releaseDate = oldMeta.releaseDate ?? product.registDate
        let updatedMeta = ExternalWorkMetadata(
            price: oldMeta.price ?? product.price,
            officialPrice: oldMeta.officialPrice ?? product.officialPrice,
            isOnSale: oldMeta.isOnSale || (product.isSale == true),
            discountRate: oldMeta.discountRate ?? product.discountRate,
            rating: rating,
            ratingCount: oldMeta.ratingCount ?? product.rateCount,
            reviewCount: oldMeta.reviewCount ?? product.reviewCount,
            salesCount: oldMeta.salesCount ?? product.dlCount,
            releaseDate: releaseDate,
            publishedDate: oldMeta.publishedDate,
            updatedDate: oldMeta.updatedDate,
            sourceModifiedAt: oldMeta.sourceModifiedAt,
            genres: genres,
            audioChapters: oldMeta.audioChapters,
            categories: oldMeta.categories,
            creators: oldMeta.creators,
            circleName: circle,
            voiceActors: vas,
            ageRating: age,
            totalDurationSeconds: oldMeta.totalDurationSeconds,
            hasCatalogEnrichment: true,
            localizedVariants: oldMeta.localizedVariants
        )
        if var copied = try? Work(
            id: base.id,
            title: updatedMount.displayTitle ?? base.title,
            sourceId: normalized,
            sourceUrl: updatedMount.sourcePageURL?.absoluteString ?? base.sourceUrl,
            circleName: circle ?? base.circleName,
            sourceMount: updatedMount
        ) {
            copied.externalMetadata = updatedMeta
            self.work = copied
        }
        ExternalPersonalLibraryStore.shared.applyDLsiteEnrichment(
            identityKey: mount.identityKey,
            coverURLString: product.imageMainURL,
            title: product.workName,
            circleName: product.makerName,
            voiceActors: vas,
            genres: genres,
            rating: rating,
            durationSeconds: oldMeta.totalDurationSeconds,
            ageLabel: age,
            releaseDate: releaseDate
        )
    }

    private static func needsExternalTrackEnrichment(in nodes: [TrackNode]) -> Bool {
        audioNodesWithPaths(in: nodes).contains { $0.node.size == nil || $0.node.duration == nil }
            || nodes.flatMap { $0.flattenLeaves() }.contains { $0.fileExtension == "m3u8" && $0.duration == nil }
    }

    private func enrichTracksWithinBudget(nodes: [TrackNode],
                                          ref: SourceWorkRef,
                                          baseWork: Work,
                                          mount: SourceMountIdentity,
                                          descriptor: ExternalSourceDescriptor,
                                          provider: any ExternalSourceProvider,
                                          generation: UInt64) async {
        let enrichmentTask = Task {
            await provider.enrichTracks(nodes, ref: ref)
        }
        let budget = richEnrichmentTimeoutNanoseconds
        let quickEnriched: [TrackNode]?
        if budget > 0 {
            let race = QuickEnrichmentRace()
            let awaiterTask = Task {
                let enriched = await enrichmentTask.value
                race.complete(with: enriched)
            }
            let timerTask = Task {
                try? await Task.sleep(nanoseconds: budget)
                race.complete(with: nil)
            }
            quickEnriched = await withTaskCancellationHandler {
                await race.wait()
            } onCancel: {
                enrichmentTask.cancel()
                awaiterTask.cancel()
                timerTask.cancel()
                race.complete(with: nil)
            }
            timerTask.cancel()
        } else {
            quickEnriched = nil
        }

        guard isCurrentLoad(generation), !Task.isCancelled else {
            enrichmentTask.cancel()
            return
        }

        if let enrichedNodes = quickEnriched {
            applyLoadedExternalTracks(nodes: enrichedNodes, baseWork: baseWork, mount: mount, descriptor: descriptor)
            launchSingleTrackChapterResolutionIfNeeded(
                nodes: enrichedNodes, ref: ref, mount: mount, provider: provider, generation: generation
            )
        } else {
            applyLoadedExternalTracks(nodes: nodes, baseWork: baseWork, mount: mount, descriptor: descriptor)
            trackEnrichmentTask?.cancel()
            trackEnrichmentTask = Task { [weak self] in
                let lateNodes = await withTaskCancellationHandler {
                    await enrichmentTask.value
                } onCancel: {
                    enrichmentTask.cancel()
                }
                guard !Task.isCancelled, let self, self.isCurrentLoad(generation) else { return }
                self.applyEnrichedExternalTracks(lateNodes, mount: mount, descriptor: descriptor)
                self.launchSingleTrackChapterResolutionIfNeeded(
                    nodes: lateNodes, ref: ref, mount: mount, provider: provider, generation: generation
                )
            }
        }
    }

    private func applyLoadedExternalTracks(nodes: [TrackNode],
                                           baseWork: Work,
                                           mount: SourceMountIdentity,
                                           descriptor: ExternalSourceDescriptor) {
        let batch = buildExternalAudioTracks(from: nodes, work: baseWork, mount: mount, descriptor: descriptor)
        self.work = Self.withSummedDuration(from: nodes, onto: baseWork)
        self.tracks = nodes
        ExternalPersonalLibraryStore.shared.clearWebWorkRemoved(identityKey: mount.identityKey, updatedWork: baseWork)
        // 只有"返回的树完全不带嵌套"才说明来源是按需展开的目录型来源：
        // 它把每个子目录建成 `children: []` 占位，等 `fillDirectory` 补齐。
        self.loadsDirectoriesOnDemand = !Self.containsNestedDirectory(nodes)
        self.directoryLoadStates = Self.initialDirectoryStates(in: nodes, lazy: true)
        self.locatedAudioTracks = batch.tracks
        if let failure = batch.firstFailure { reportError(failure, from: .load) }
    }

    private func applyEnrichedExternalTracks(_ enrichedNodes: [TrackNode],
                                             mount: SourceMountIdentity,
                                             descriptor: ExternalSourceDescriptor) {
        let mergedNodes = Self.preservingLoadedDirectories(from: self.tracks, into: enrichedNodes)
        self.tracks = mergedNodes
        let baseWork = self.work ?? self.initialWork
        let updatedWork = Self.withSummedDuration(from: mergedNodes, onto: baseWork)
        self.work = updatedWork
        self.locatedAudioTracks = buildExternalAudioTracks(
            from: mergedNodes, work: updatedWork, mount: mount, descriptor: descriptor
        ).tracks
    }

    private func launchTrackEnrichment(nodes: [TrackNode],
                                       ref: SourceWorkRef,
                                       mount: SourceMountIdentity,
                                       descriptor: ExternalSourceDescriptor,
                                       provider: any ExternalSourceProvider,
                                       generation: UInt64) {
        trackEnrichmentTask?.cancel()
        trackEnrichmentTask = Task { [weak self] in
            let enrichedNodes = await provider.enrichTracks(nodes, ref: ref)
            guard !Task.isCancelled, let self, self.isCurrentLoad(generation) else { return }
            self.applyEnrichedExternalTracks(enrichedNodes, mount: mount, descriptor: descriptor)
            self.launchSingleTrackChapterResolutionIfNeeded(
                nodes: enrichedNodes, ref: ref, mount: mount, provider: provider, generation: generation
            )
        }
    }

    private func launchSingleTrackChapterResolutionIfNeeded(
        nodes: [TrackNode],
        ref: SourceWorkRef,
        mount: SourceMountIdentity,
        provider: any ExternalSourceProvider,
        generation: UInt64
    ) {
        let audioEntries = Self.audioNodesWithPaths(in: nodes)
        guard audioEntries.count == 1,
              let singleNode = audioEntries.first?.node,
              (work?.externalMetadata?.audioChapters.isEmpty ?? true) else {
            return
        }
        singleTrackChapterTask?.cancel()
        singleTrackChapterTask = Task { [weak self] in
            guard let self, self.isCurrentLoad(generation), !Task.isCancelled else { return }
            let embedded = await provider.embeddedAudioChapters(for: ref)
            guard !Task.isCancelled, self.isCurrentLoad(generation) else { return }
            if !embedded.isEmpty {
                self.applyResolvedAudioChapters(embedded)
                return
            }
            guard !APIClient.isPureOfflineMode,
                  let singleDuration = singleNode.duration,
                  singleDuration >= 120,
                  let rjID = SingleTrackChapterAligner.numericRJID(from: mount.catalogRJ) else {
                return
            }
            let catalogTracks: [TrackNode]
            if let cached = await SingleTrackChapterCatalogCache.shared.tracks(for: rjID) {
                catalogTracks = cached
            } else {
                let fetched = (try? await self.api.getTracks(id: rjID)) ?? []
                await SingleTrackChapterCatalogCache.shared.store(fetched, for: rjID)
                catalogTracks = fetched
            }
            guard !Task.isCancelled, self.isCurrentLoad(generation), !catalogTracks.isEmpty else { return }
            let rawTrackKey = singleNode.sourceTrackMount?.rawTrackKey
            let aligned = SingleTrackChapterAligner.align(
                singleTrackKey: rawTrackKey,
                singleTrackDuration: singleDuration,
                catalogTracks: catalogTracks
            )
            guard !aligned.isEmpty else { return }
            self.applyResolvedAudioChapters(aligned)
        }
    }

    private func applyResolvedAudioChapters(_ chapters: [ExternalAudioChapter]) {
        guard !chapters.isEmpty,
              let currentWork = self.work,
              (currentWork.externalMetadata?.audioChapters.isEmpty ?? true) else {
            return
        }
        var copy = currentWork
        copy.externalMetadata = (currentWork.externalMetadata ?? ExternalWorkMetadata()).withAudioChapters(chapters)
        self.work = copy
    }

    private static func preservingResolvedChapters(from previous: Work?, into next: Work) -> Work {
        guard (next.externalMetadata?.audioChapters.isEmpty ?? true),
              let previousChapters = previous?.externalMetadata?.audioChapters,
              !previousChapters.isEmpty else {
            return next
        }
        var copy = next
        copy.externalMetadata = (next.externalMetadata ?? ExternalWorkMetadata()).withAudioChapters(previousChapters)
        return copy
    }

    private static func preservingLoadedDirectories(from current: [TrackNode], into enriched: [TrackNode]) -> [TrackNode] {
        guard current.count == enriched.count else { return enriched }
        return zip(current, enriched).map { existing, updated in
            guard existing.isFolder, updated.isFolder,
                  let existingChildren = existing.children, !existingChildren.isEmpty else {
                return updated
            }
            if updated.children?.isEmpty != false {
                return (try? TrackNode(
                    type: updated.type, title: updated.title, hash: updated.hash, work: updated.work,
                    workTitle: updated.workTitle, mediaStreamUrl: updated.mediaStreamUrl,
                    mediaDownloadUrl: updated.mediaDownloadUrl, size: updated.size, duration: updated.duration,
                    children: existingChildren, sourceTrackMount: updated.sourceTrackMount,
                    sourceModifiedAt: updated.sourceModifiedAt, formatHint: updated.formatHint
                )) ?? updated
            }
            let mergedChildren = preservingLoadedDirectories(from: existingChildren, into: updated.children ?? [])
            return (try? TrackNode(
                type: updated.type, title: updated.title, hash: updated.hash, work: updated.work,
                workTitle: updated.workTitle, mediaStreamUrl: updated.mediaStreamUrl,
                mediaDownloadUrl: updated.mediaDownloadUrl, size: updated.size, duration: updated.duration,
                children: mergedChildren, sourceTrackMount: updated.sourceTrackMount,
                sourceModifiedAt: updated.sourceModifiedAt, formatHint: updated.formatHint
            )) ?? updated
        }
    }

    private static func withSummedDuration(from nodes: [TrackNode], onto work: Work) -> Work {
        if let existingDuration = work.externalMetadata?.totalDurationSeconds, existingDuration > 0 {
            return work
        }
        let durations = audioNodesWithPaths(in: nodes).compactMap(\.node.duration).filter { $0 > 0 }
        guard !durations.isEmpty else { return work }
        let summed = Int(durations.reduce(0, +).rounded())
        guard summed > 0 else { return work }
        var copy = work
        let existing = work.externalMetadata ?? ExternalWorkMetadata()
        copy.externalMetadata = ExternalWorkMetadata(
            price: existing.price,
            officialPrice: existing.officialPrice,
            isOnSale: existing.isOnSale,
            discountRate: existing.discountRate,
            rating: existing.rating,
            ratingCount: existing.ratingCount,
            reviewCount: existing.reviewCount,
            salesCount: existing.salesCount,
            releaseDate: existing.releaseDate,
            publishedDate: existing.publishedDate,
            updatedDate: existing.updatedDate,
            sourceModifiedAt: existing.sourceModifiedAt,
            genres: existing.genres,
            audioChapters: existing.audioChapters,
            categories: existing.categories,
            creators: existing.creators,
            circleName: existing.circleName,
            voiceActors: existing.voiceActors,
            ageRating: existing.ageRating,
            totalDurationSeconds: summed,
            hasCatalogEnrichment: existing.hasCatalogEnrichment,
            localizedVariants: existing.localizedVariants
        )
        return copy
    }

    private struct ExternalTrackBatch {
        let tracks: [LocatedAudioTrack]
        let firstFailure: Error?
    }

    /// 只建立目录返回的真实音轨引用；未解析的 URL 留空，轮到播放时再请求。
    private func buildExternalAudioTracks(from nodes: [TrackNode],
                                          work: Work,
                                          mount: SourceMountIdentity,
                                          descriptor: ExternalSourceDescriptor,
                                          directoryPath: [Int] = []) -> ExternalTrackBatch {
        var result: [LocatedAudioTrack] = []
        var firstFailure: Error?
        for located in Self.audioNodesWithPaths(in: nodes, directoryPath: directoryPath) {
            do {
                let track = try makeExternalTrack(for: located.node, work: work, mount: mount,
                                                   descriptor: descriptor)
                result.append(LocatedAudioTrack(path: located.path, track: track))
            } catch {
                if firstFailure == nil { firstFailure = error }
            }
        }
        return ExternalTrackBatch(tracks: result, firstFailure: firstFailure)
    }

    private func makeExternalTrack(for node: TrackNode, work: Work, mount: SourceMountIdentity,
                                    descriptor: ExternalSourceDescriptor) throws -> AudioTrack {
        guard let trackKey = node.sourceTrackMount?.rawTrackKey, !trackKey.isEmpty else {
            throw ExternalSourceError.mediaNotFound
        }
        let reference = SourceTrackRef(
            work: SourceWorkRef(descriptor: descriptor, rawWorkKey: mount.rawWorkKey), rawTrackKey: trackKey)
        guard let track = AudioTrack.external(from: node,
                                             work: work,
                                             mount: mount,
                                             capabilities: descriptor.capabilities,
                                             workTitle: work.title.isEmpty ? nil : work.title,
                                             sourceTrackRef: reference,
                                             isFromDirectoryTree: descriptor.providerID == ExternalSourceID.alistProvider) else {
            throw ExternalSourceError.unsupportedMedia
        }
        return track
    }

    /// 按文件树下标收集音频节点，路径与 asmr.one 侧的下标语义保持一致。
    private static func audioNodesWithPaths(in nodes: [TrackNode],
                                            directoryPath: [Int] = []) -> [(path: [Int], node: TrackNode)] {
        var result: [(path: [Int], node: TrackNode)] = []
        for (index, node) in nodes.enumerated() {
            let nodePath = directoryPath + [index]
            if node.isFolder, let children = node.children {
                result.append(contentsOf: audioNodesWithPaths(in: children, directoryPath: nodePath))
            } else if node.isAudio {
                result.append((path: nodePath, node: node))
            }
        }
        return result
    }

    /// 从头播放应用当前偏好，路径映射保留原目录的媒体 URL 与字幕。
    func automaticPlaybackTracks(formatOrder: [String],
                                 preferNoSoundEffects: Bool,
                                 preferSleepVersion: Bool = false) -> [AudioTrack] {
        let paths = TrackSelectionPolicy.selectedAudioPaths(
            in: tracks, formatOrder: formatOrder,
            preferNoSoundEffects: preferNoSoundEffects,
            preferSleepVersion: preferSleepVersion
        )
        return audioTracks(at: paths).map(\.track)
    }

    /// 断点是用户此前播放的明确版本，不能被新的自动偏好替换。
    func resumePlaybackQueue(trackHash: String, formatOrder: [String]) -> (tracks: [AudioTrack], startIndex: Int)? {
        let matches = locatedAudioTracks.filter { $0.track.hash == trackHash }
        // 旧断点只有 hash，没有目录身份；重复资源不能猜测恢复到第一个目录。
        guard matches.count == 1, let located = matches.first,
              let requested = TrackNode.node(at: located.path, in: tracks) else { return nil }
        return playbackQueue(at: located.path, requested: requested, formatOrder: formatOrder)
    }

    /// 有目录身份时优先精确定位；旧快照仅允许唯一 hash，不根据标题猜测版本。
    func resumePlaybackQueue(track: AudioTrack, formatOrder: [String]) -> (tracks: [AudioTrack], startIndex: Int)? {
        guard let context = track.subtitleContext else {
            guard let hash = track.hash, !hash.isEmpty else { return nil }
            return resumePlaybackQueue(trackHash: hash, formatOrder: formatOrder)
        }
        let matches = locatedAudioTracks.filter {
            $0.track.subtitleContext?.stableKey == context.stableKey
                && (track.hash == nil || $0.track.hash == track.hash)
        }
        guard matches.count == 1, let located = matches.first,
              let requested = TrackNode.node(at: located.path, in: tracks) else { return nil }
        return playbackQueue(at: located.path, requested: requested, formatOrder: formatOrder)
    }

    /// 收集与指定视频处于同一目录层级的可播视频节点，供全屏分集切换与「只听音频」连播复用。
    func siblingVideoNodes(for node: TrackNode) -> (nodes: [TrackNode], startIndex: Int) {
        let siblings = Self.siblingNodes(containing: node, in: tracks) ?? [node]
        let videos = siblings.filter(\.isNativelyPlayableVideoFile)
        if let idx = videos.firstIndex(where: { $0.id == node.id }) {
            return (videos, idx)
        }
        return ([node], 0)
    }

    /// 将同目录原生可播视频转为「只听音频」队列（支持主站、自建与外源）。
    func videoAudioOnlyPlaybackQueue(for selectedNode: TrackNode) -> (tracks: [AudioTrack], startIndex: Int)? {
        guard selectedNode.isNativelyPlayableVideoFile else { return nil }
        let siblingGroup = siblingVideoNodes(for: selectedNode)
        let currentWork = work ?? initialWork
        if let mount = currentWork.sourceMount,
           let provider = externalSources?.provider(for: mount) {
            let built = siblingGroup.nodes.compactMap { candidate -> AudioTrack? in
                guard let trackKey = candidate.sourceTrackMount?.rawTrackKey, !trackKey.isEmpty else { return nil }
                let ref = SourceTrackRef(
                    work: SourceWorkRef(descriptor: provider.descriptor, rawWorkKey: mount.rawWorkKey),
                    rawTrackKey: trackKey
                )
                return AudioTrack.external(
                    from: candidate,
                    work: currentWork,
                    mount: mount,
                    capabilities: provider.descriptor.capabilities,
                    workTitle: currentWork.title.isEmpty ? nil : currentWork.title,
                    circleName: currentWork.circleTitle.isEmpty ? nil : currentWork.circleTitle,
                    sourceTrackRef: ref,
                    voiceActors: AudioTrack.normalizedVoiceActors(from: currentWork.vas),
                    allowsPlayableVideo: true,
                    isFromDirectoryTree: provider.descriptor.providerID == ExternalSourceID.alistProvider
                )
            }
            guard !built.isEmpty else { return nil }
            let start = built.firstIndex(where: { $0.hash == selectedNode.sourceTrackMount?.rawTrackKey }) ?? 0
            return (built, start)
        }

        let operationBaseURL = api.client.effectiveBaseURL(for: originRoute)
        let coverURL = api.client.coverURL(workId: activeWorkID, type: "main", baseURL: operationBaseURL).absoluteString
        let preferredRoute: AudioMediaRoute = switch originRoute {
        case .official: .asmrOne
        case .selfHosted(let routeOverride): .selfHosted(headers: routeOverride.additionalHeaders)
        case nil: api.client.preferredMediaRoute
        }
        let selfHostedServerID: UUID? = switch originRoute {
        case .official:
            nil
        case .selfHosted(let routeOverride):
            routeOverride.serverID
        case nil:
            preferredRoute.isSelfHosted
                ? (SelfHostedServerStore.shared.routeOverride(forURL: operationBaseURL)?.serverID ?? SelfHostedServerStore.shared.activeServer?.id)
                : nil
        }
        let resolvedSourceId = normalizeSourceId(currentWork.sourceId)
            ?? (currentWork.hasRealRJ ? currentWork.displayId : nil)
        let resolvedTitle = currentWork.title.isEmpty ? nil : currentWork.title
        let resolvedCircle = currentWork.circleTitle.isEmpty ? nil : currentWork.circleTitle
        let resolvedVAs = AudioTrack.normalizedVoiceActors(from: currentWork.vas)
        let hasFormalCatalogMetadata = currentWork.hasStructuredCatalogMetadata
        let built = siblingGroup.nodes.compactMap { candidate in
            AudioTrack(
                from: candidate,
                workId: activeWorkID,
                baseURL: operationBaseURL,
                artworkUrl: coverURL,
                lyricUrl: nil,
                sourceId: resolvedSourceId,
                workTitle: resolvedTitle,
                circleName: resolvedCircle,
                subtitleContext: nil,
                voiceActors: resolvedVAs,
                mediaRoute: preferredRoute,
                allowsPlayableVideo: true,
                hasFormalCatalogMetadata: hasFormalCatalogMetadata,
                selfHostedServerID: selfHostedServerID
            )
        }
        guard !built.isEmpty else { return nil }
        let start = built.firstIndex(where: { $0.hash == selectedNode.hash || $0.title == selectedNode.title }) ?? 0
        return (built, start)
    }

    private static func siblingNodes(containing target: TrackNode, in tree: [TrackNode]) -> [TrackNode]? {
        if tree.contains(where: { $0.id == target.id }) {
            return tree
        }
        for node in tree where node.isFolder {
            if let children = node.children,
               let found = siblingNodes(containing: target, in: children) {
                return found
            }
        }
        return nil
    }

    /// 保留构建时的目录身份与字幕；同 hash 出现在其他目录时不扩张或串换当前队列。
    func playbackQueue(at nodePath: [Int], requested: TrackNode,
                       formatOrder: [String]) -> (tracks: [AudioTrack], startIndex: Int)? {
        guard TrackNode.node(at: nodePath, in: tracks) == requested else { return nil }
        let selectedPaths = TrackSelectionPolicy.siblingAudioPaths(
            in: tracks, for: nodePath, formatOrder: formatOrder
        )
        let selected = audioTracks(at: selectedPaths)
        guard let startIndex = selected.firstIndex(where: { $0.path == nodePath }) else { return nil }
        return (selected.map(\.track), startIndex)
    }

    /// 只校验当前节点与队列；包括点击轨在内的所有待解析引用统一交给播放器。
    func prepareForPlayback(at nodePath: [Int], node: TrackNode,
                            formatOrder: [String] = TrackSelectionPolicy.defaultAudioFormats) async -> Bool {
        guard node.isAudio, matchesCurrentNode(node, at: nodePath) else { return false }
        guard work?.sourceMount != nil else {
            return locatedAudioTracks.contains { $0.path == nodePath }
        }
        // 刷新期间仍可能显示旧树；不能把旧节点登记进新加载代次。
        guard !isLoading else { return false }
        let selected = TrackSelectionPolicy.siblingAudioPaths(
            in: tracks, for: nodePath, formatOrder: formatOrder
        )
        guard selected.contains(nodePath) else { return false }
        guard locatedAudioTracks.contains(where: { $0.path == nodePath }) else {
            reportError(ExternalSourceError.unsupportedMedia, from: .playback(nodePath))
            return false
        }
        clearPlaybackFailure(at: nodePath)
        return true
    }

    private func reportError(_ failure: Error, from source: ErrorSource) {
        switch source {
        case .load: loadFailure = failure
        case .playback(let path): playbackFailure = (path, failure)
        }
    }

    /// 队列校验通过不能清除独立的详情加载失败。
    private func clearPlaybackFailure(at path: [Int]) {
        if playbackFailure?.path == path { playbackFailure = nil }
    }

    private func isCurrentLoad(_ generation: UInt64) -> Bool {
        generation == loadGeneration && !Task.isCancelled
    }

    /// 子项加载不改变节点身份；返回时只接受同一路径上的同一节点。
    private func matchesCurrentNode(_ node: TrackNode, at path: [Int]) -> Bool {
        guard let current = TrackNode.node(at: path, in: tracks) else { return false }
        return current.id == node.id && current.type == node.type
            && current.sourceTrackMount == node.sourceTrackMount
    }

    private func audioTracks(at paths: [[Int]]) -> [LocatedAudioTrack] {
        let byPath = Dictionary(uniqueKeysWithValues: locatedAudioTracks.map { ($0.path, $0) })
        return paths.compactMap { byPath[$0] }
    }

    // MARK: - 目录按需展开

    func directoryLoadState(at path: [Int]) -> ExternalDirectoryLoadState {
        guard !path.isEmpty else { return .loaded }
        return directoryLoadStates[path] ?? .idle
    }

    /// 计算目录型来源的偏好目录路径。仅基于当前已知树结构推断唯一确定分支，不发起额外网络请求。
    func conservativePreferredDirectoryPath() -> [Int] {
        var path: [Int] = []
        for _ in 0..<32 {
            guard let siblings = TrackNode.nodes(at: path, in: tracks) else { return [] }
            if siblings.contains(where: \.isAudio) { return path }
            let folders = siblings.indices.filter { siblings[$0].isFolder }
            guard folders.count == 1, let only = folders.first else { return path }
            let childPath = path + [only]
            // 未加载：内容未知，但"打开的落点"是确定的；返回它，由文件浏览器按需加载。
            guard directoryLoadState(at: childPath) == .loaded else { return childPath }
            if isSubtreeFullyLoaded(at: childPath), isAudioFree(at: childPath) { return [] }
            path = childPath
        }
        return path
    }

    /// 该路径下的子树是否已完整展开：所有层级的目录都是 `.loaded`。
    /// 只有完整展开的子树，"里面没有音频"才是可以确定的事实，而不是"还没看到"。
    private func isSubtreeFullyLoaded(at path: [Int]) -> Bool {
        guard let nodes = TrackNode.nodes(at: path, in: tracks) else { return false }
        return Self.allFoldersLoaded(in: nodes, states: directoryLoadStates, path: path)
    }

    /// 未展开包含"尚未请求"（`.idle`）、"请求中"（`.loading`）与"请求失败"（`.failed`）：
    /// 三者都意味着该目录的内容未知，不能当作空目录参与目录等价证明。
    private static func allFoldersLoaded(in nodes: [TrackNode],
                                         states: [[Int]: ExternalDirectoryLoadState],
                                         path: [Int]) -> Bool {
        for (index, node) in nodes.enumerated() where node.isFolder {
            let nodePath = path + [index]
            guard states[nodePath] == .loaded else { return false }
            if !allFoldersLoaded(in: node.children ?? [], states: states, path: nodePath) {
                return false
            }
        }
        return true
    }

    /// 该路径下**已展开部分**是否一点音频都没有。必须与 `isSubtreeFullyLoaded` 同时成立
    /// 才能当作"确定没有音频"；只填了一层时下一层的占位目录在这里同样是空的。
    private func isAudioFree(at path: [Int]) -> Bool {
        guard let node = TrackNode.node(at: path, in: tracks) else { return false }
        return node.flattenAudio().isEmpty
    }

    /// 检查节点集合中是否包含带有非空子节点的目录，用于区分完整树与按需展开占位树。
    private static func containsNestedDirectory(_ nodes: [TrackNode]) -> Bool {
        nodes.contains { $0.isFolder && $0.children?.isEmpty == false }
    }

    private static func initialDirectoryStates(in nodes: [TrackNode], lazy: Bool,
                                                directoryPath: [Int] = []) -> [[Int]: ExternalDirectoryLoadState] {
        var states: [[Int]: ExternalDirectoryLoadState] = [:]
        for (index, node) in nodes.enumerated() where node.isFolder {
            let path = directoryPath + [index]
            let hasChildren = node.children?.isEmpty == false
            states[path] = !lazy || hasChildren ? .loaded : .idle
            if let children = node.children {
                states.merge(initialDirectoryStates(in: children, lazy: lazy, directoryPath: path),
                             uniquingKeysWith: { _, new in new })
            }
        }
        return states
    }

    /// 展开一个尚未加载的目录：只取该目录一层，并把结果写回文件树。
    /// 目录型来源的层级数量不可预知，因此不做整树预取；失败保留原因并允许再次进入重试。
    func fillDirectory(at path: [Int]) async {
        guard !isLoading else { return }
        guard let node = TrackNode.node(at: path, in: tracks), node.isFolder else { return }
        switch directoryLoadState(at: path) {
        case .loading, .loaded: return
        case .idle, .failed: break
        }
        let generation = loadGeneration
        directoryLoadStates[path] = .loading
        defer {
            if generation == loadGeneration, directoryLoadStates[path] == .loading {
                directoryLoadStates[path] = .idle
            }
        }

        do {
            guard let registry = externalSources,
                  let work, let mount = work.sourceMount,
                  let provider = registry.provider(for: mount) else {
                throw ExternalSourceError.providerUnavailable
            }
            guard let mountKey = node.sourceTrackMount?.rawTrackKey, !mountKey.isEmpty else {
                throw ExternalSourceError.invalidResponse
            }
            let ref = SourceWorkRef(descriptor: provider.descriptor, rawWorkKey: mount.rawWorkKey)
            let children = try await provider.fetchTracks(inDirectory: mountKey, ref: ref)
            guard isCurrentLoad(generation), matchesCurrentNode(node, at: path) else { return }
            let batch = buildExternalAudioTracks(from: children, work: work, mount: mount,
                                                  descriptor: provider.descriptor, directoryPath: path)
            tracks = try Self.replacingNode(at: path, in: tracks, with: children)
            locatedAudioTracks.removeAll { $0.path.starts(with: path) }
            locatedAudioTracks.append(contentsOf: batch.tracks)
            locatedAudioTracks.sort { $0.path.lexicographicallyPrecedes($1.path) }
            directoryLoadStates.merge(Self.initialDirectoryStates(in: children, lazy: true,
                                                                  directoryPath: path),
                                      uniquingKeysWith: { _, new in new })
            directoryLoadStates[path] = .loaded
            if let failure = batch.firstFailure { reportError(failure, from: .load) }
        } catch is CancellationError {
            return
        } catch {
            guard isCurrentLoad(generation), matchesCurrentNode(node, at: path) else { return }
            directoryLoadStates[path] = .failed(NetworkErrorText.message(for: error))
        }
    }

    /// 原地替换某目录的子节点，保留其余层级与顺序。
    private static func replacingNode(at path: [Int], in nodes: [TrackNode],
                                      with children: [TrackNode]) throws -> [TrackNode] {
        guard let index = path.first, nodes.indices.contains(index) else {
            throw ExternalSourceError.invalidResponse
        }
        var result = nodes
        let node = nodes[index]
        let remaining = Array(path.dropFirst())
        let resolved: [TrackNode]
        if remaining.isEmpty {
            resolved = children
        } else {
            resolved = try replacingNode(at: remaining, in: node.children ?? [], with: children)
        }
        let rebuilt = try TrackNode(
            type: node.type,
            title: node.title,
            hash: node.hash,
            work: node.work,
            workTitle: node.workTitle,
            mediaStreamUrl: node.mediaStreamUrl,
            mediaDownloadUrl: node.mediaDownloadUrl,
            size: node.size,
            duration: node.duration,
            children: resolved,
            sourceTrackMount: node.sourceTrackMount,
            sourceModifiedAt: node.sourceModifiedAt
        )
        result[index] = rebuilt
        return result
    }

    /// 在线字幕与本地字幕使用相同路径规则，队列仍保留原树下标。
    private func buildAudioTracks(from nodes: [TrackNode], targetWorkID: Int, sourceId: String?,
                                  workTitle: String?, circleName: String?,
                                  voiceActors: [String]? = nil,
                                  operationBaseURL: URL,
                                  hasFormalCatalogMetadata: Bool = false) -> [LocatedAudioTrack] {
        let coverURL = api.client.coverURL(workId: targetWorkID, type: "main",
                                            baseURL: operationBaseURL).absoluteString
        let leaves = locatedLeaves(in: nodes)
        let subtitles = leaves.filter { isSubtitleCandidate($0) }
        let subtitleByID = Dictionary(uniqueKeysWithValues: subtitles.map { ($0.id, $0.node) })
        let candidates = subtitles.map {
            SubtitlePathCandidate(id: $0.id, path: $0.names, scopeID: $0.duplicateScopeID)
        }
        return leaves.filter { $0.node.isAudio }.compactMap { leaf in
            let matchedID = SubtitleMatching.automaticMatch(audioPath: leaf.names, candidates: candidates,
                                                            audioScopeID: leaf.duplicateScopeID)
            let lyric = matchedID.flatMap { subtitleByID[$0] }.flatMap {
                subtitleStreamURL(for: $0, operationBaseURL: operationBaseURL)
            }
            let preferredRoute: AudioMediaRoute = switch originRoute {
            case .official: .asmrOne
            case .selfHosted(let routeOverride): .selfHosted(headers: routeOverride.additionalHeaders)
            case nil: api.client.preferredMediaRoute
            }
            let selfHostedServerID: UUID? = switch originRoute {
            case .official:
                nil
            case .selfHosted(let routeOverride):
                routeOverride.serverID
            case nil:
                preferredRoute.isSelfHosted
                    ? (SelfHostedServerStore.shared.routeOverride(forURL: operationBaseURL)?.serverID ?? SelfHostedServerStore.shared.activeServer?.id)
                    : nil
            }
            let catalogueID: String = switch originRoute {
            case .official:
                "asmr.one"
            case .selfHosted(let routeOverride):
                "selfhosted_\(routeOverride.serverID)"
            case nil:
                preferredRoute.isSelfHosted
                    ? (SelfHostedServerStore.shared.activeServer.map { "selfhosted_\($0.id)" } ?? "selfhosted")
                    : "asmr.one"
            }
            let context = leaf.hasStableContext
                ? SubtitleTrackContext(catalogueID: catalogueID, workID: targetWorkID, sourceID: sourceId,
                                       relativePath: leaf.names, trackHash: leaf.node.hash,
                                       duration: leaf.node.duration, scopeDisambiguator: leaf.scopeDisambiguator)
                : nil
            guard let track = AudioTrack(from: leaf.node, workId: targetWorkID,
                                         baseURL: operationBaseURL, artworkUrl: coverURL,
                                         lyricUrl: lyric, sourceId: sourceId,
                                         workTitle: workTitle, circleName: circleName,
                                         subtitleContext: context,
                                         voiceActors: voiceActors,
                                         mediaRoute: preferredRoute,
                                         hasFormalCatalogMetadata: hasFormalCatalogMetadata,
                                         selfHostedServerID: selfHostedServerID) else { return nil }
            return LocatedAudioTrack(path: leaf.path, track: track)
        }
    }

    private struct LocatedLeaf {
        let node: TrackNode
        let path: [Int]
        let names: [String]
        let scopeDisambiguator: String?
        /// 仅在路径经过重名兄弟目录时非空，既隔离重名目录又不阻断 WAV/LRC 等正常跨文件夹配对。
        let duplicateScopeID: String?
        let hasStableContext: Bool
        var id: String { path.map(String.init).joined(separator: ".") }
    }

    private func locatedLeaves(in nodes: [TrackNode], path: [Int] = [], names: [String] = [],
                               scopes: [String] = [], duplicatePath: [Int] = [],
                               hasStableContext: Bool = true) -> [LocatedLeaf] {
        let folders = Dictionary(grouping: nodes.filter(\.isFolder)) {
            SubtitleMatching.directoryComparisonKey($0.title)
        }
        let audioPeers = Dictionary(grouping: nodes.filter(\.isAudio)) {
            SubtitleMatching.directoryComparisonKey($0.title)
        }
        return nodes.enumerated().flatMap { index, node -> [LocatedLeaf] in
            let nextPath = path + [index]
            let nextNames = names + [node.title]
            if node.isFolder {
                let peers = folders[SubtitleMatching.directoryComparisonKey(node.title)] ?? []
                let isRepeated = peers.count > 1
                let evidence = isRepeated ? directoryEvidence(node) : ""
                let canDistinguish = !isRepeated || peers.filter { directoryEvidence($0) == evidence }.count == 1
                let nextScopes = isRepeated ? scopes + [evidence] : scopes
                let nextDuplicatePath = isRepeated ? duplicatePath + [index] : duplicatePath
                return locatedLeaves(in: node.children ?? [], path: nextPath, names: nextNames,
                                     scopes: nextScopes, duplicatePath: nextDuplicatePath,
                                     hasStableContext: hasStableContext && canDistinguish)
            }
            let peers = node.isAudio ? audioPeers[SubtitleMatching.directoryComparisonKey(node.title)] ?? [] : []
            let isRepeated = peers.count > 1
            let canDistinguish = !isRepeated || (node.hash != nil && peers.filter { $0.hash == node.hash }.count == 1)
            let leafScopes = isRepeated ? scopes + [SubtitleContentHash.identity(["audio", node.hash ?? ""])] : scopes
            let duplicateScopeID = duplicatePath.isEmpty ? nil : duplicatePath.map(String.init).joined(separator: ".")
            return [LocatedLeaf(node: node, path: nextPath, names: nextNames,
                                scopeDisambiguator: leafScopes.isEmpty ? nil : SubtitleContentHash.identity(leafScopes),
                                duplicateScopeID: duplicateScopeID,
                                hasStableContext: hasStableContext && canDistinguish)]
        }
    }

    /// 重名目录没有服务端身份时，用与排序无关的音频结构消歧；完全相同则拒绝永久绑定。
    private func directoryEvidence(_ node: TrackNode) -> String {
        if let hash = node.hash, !hash.isEmpty {
            return SubtitleContentHash.identity(["folder", hash])
        }
        let children = (node.children ?? []).compactMap { child -> String? in
            if child.isFolder { return directoryEvidence(child) }
            guard child.isAudio else { return nil }
            return SubtitleContentHash.identity([child.title.precomposedStringWithCanonicalMapping, child.hash ?? ""])
        }.sorted()
        return SubtitleContentHash.identity([node.title.precomposedStringWithCanonicalMapping] + children)
    }

    private static let nonSubtitleTextKeywords = [
        "readme", "info", "notice", "license", "changelog", "credit",
        "说明", "注意", "免责", "简介", "はじめに", "お読みください", "利用規約"
    ]

    private func isSubtitleCandidate(_ leaf: LocatedLeaf) -> Bool {
        let node = leaf.node
        if node.isSubtitleFile { return true }
        guard node.fileExtension == "txt" else { return false }
        let lower = node.title.lowercased()
        if lower.contains("lyric") || node.title.contains("歌词") || node.title.contains("字幕") {
            return true
        }
        guard !Self.nonSubtitleTextKeywords.contains(where: { lower.contains($0) }) else {
            return false
        }
        return leaf.names.dropLast().contains { SubtitleMatching.isSubtitleWrapperDirectoryName($0) }
    }

    private func subtitleStreamURL(for node: TrackNode, operationBaseURL: URL) -> String? {
        if let raw = node.mediaStreamUrl,
           let resolved = SelfHostedServerStore.resolveURLString(raw, against: operationBaseURL) {
            return resolved.absoluteString
        }
        guard let hash = node.hash else { return nil }
        let parts = hash.split(separator: "/")
        guard parts.count == 2 else { return nil }
        return operationBaseURL
            .appendingPathComponent("api/media/stream")
            .appendingPathComponent(String(parts[0]))
            .appendingPathComponent(String(parts[1]))
            .absoluteString
    }
}

/// 用单次兑现的锁盒竞速“音轨补全”与“首屏超时”，避免 `withTaskGroup` 等待未响应取消的子任务而死锁首屏。
private final class QuickEnrichmentRace: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<[TrackNode]?, Never>?
    private var completedValue: [TrackNode]??

    func wait() async -> [TrackNode]? {
        await withCheckedContinuation { continuation in
            let immediate: [TrackNode]?? = lock.withLock {
                if let completedValue {
                    return completedValue
                }
                self.continuation = continuation
                return nil
            }
            if let immediate {
                continuation.resume(returning: immediate)
            }
        }
    }

    func complete(with value: [TrackNode]?) {
        let pending = lock.withLock { () -> CheckedContinuation<[TrackNode]?, Never>? in
            guard completedValue == nil else { return nil }
            completedValue = .some(value)
            let cont = continuation
            continuation = nil
            return cont
        }
        pending?.resume(returning: value)
    }
}
