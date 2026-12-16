import Foundation

/// 自动选轨策略，按版本偏好筛选音轨并保留章节与多碟边界。
enum TrackSelectionPolicy {
    static let audioFormatOrderStorageKey = "neiro.audioTypePreferences.formatOrder"
    static let preferNoSoundEffectsStorageKey = "neiro.audioTypePreferences.preferNoSoundEffects"
    /// 弱网有损格式优先偏好键：开启后将有损格式排在无损格式之前。
    static let preferLossyFormatsStorageKey = "neiro.audioTypePreferences.preferLossyFormats"
    /// 助眠版本优先偏好键：开启后多版本目录优先选择「安眠/睡眠」特化轨道。
    static let preferSleepVersionStorageKey = "neiro.audioTypePreferences.preferSleepVersion"
    static let defaultAudioFormats = ["flac", "wav", "mp3", "opus", "m4a", "aac"]
    /// 有损（首包更小、更适合弱网起步）的格式集合。
    static let lossyAudioFormats: Set<String> = ["mp3", "opus", "m4a", "aac"]
    static var defaultAudioFormatOrderStorageValue: String {
        defaultAudioFormats.joined(separator: ",")
    }

    /// 计算生效的格式优先级列表。开启 `preferLossyFormats` 时通过稳定分区将有损格式提升至无损格式之前，并保持各自内部相对顺序。
    /// - Parameter preferLossyFormats: 是否优先有损格式。
    static func effectiveAudioFormatOrder(storedValue: String?,
                                          preferLossyFormats: Bool) -> [String] {
        let base = audioFormatOrder(from: storedValue)
        guard preferLossyFormats else { return base }
        let lossy = base.filter { lossyAudioFormats.contains($0) }
        let lossless = base.filter { !lossyAudioFormats.contains($0) }
        return lossy + lossless
    }

    /// 解码持久化的顺序：忽略不支持/重复项，并将缺失格式按默认顺序补齐。
    static func audioFormatOrder(from storedValue: String?) -> [String] {
        let supported = Set(defaultAudioFormats)
        var seen = Set<String>()
        var order: [String] = []

        for part in (storedValue ?? defaultAudioFormatOrderStorageValue).split(separator: ",") {
            let format = part.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard supported.contains(format), seen.insert(format).inserted else { continue }
            order.append(format)
        }
        for format in defaultAudioFormats where seen.insert(format).inserted {
            order.append(format)
        }
        return order
    }

    /// 默认优先带效果音版本，再按音频格式排序；可按偏好优先无效果音或助眠版本。
    ///
    /// 同名音轨在同一父目录内去重；明确的等价版本目录按偏好选择，多碟与章节分别保留。
    ///
    /// - Parameters:
    ///   - nodes: 待筛选的文件树节点。
    ///   - formatOrder: 格式优先级，越靠前越优先；不支持及重复项会被忽略，缺失格式按默认顺序补齐。
    ///   - preferNoSoundEffects: true 优先无效果音，false 优先带效果音；无对应版本时保留现有内容。
    ///   - preferSleepVersion: true 优先助眠版本，false 按常规音轨排序；默认 false。
    /// - Returns: 选中目录内的音轨，同级同名分组保留首次出现的位置。
    static func selectAudioNodes(
        from nodes: [TrackNode],
        formatOrder: [String],
        preferNoSoundEffects: Bool,
        preferSleepVersion: Bool = false
    ) -> [TrackNode] {
        selectedAudioPaths(in: nodes, formatOrder: formatOrder,
                           preferNoSoundEffects: preferNoSoundEffects,
                           preferSleepVersion: preferSleepVersion)
            .compactMap { TrackNode.node(at: $0, in: nodes) }
    }

    /// 自动队列保留原树位置，避免相同 hash 或名称将其他目录的字幕带入队列。
    static func selectedAudioPaths(
        in tree: [TrackNode],
        formatOrder: [String],
        preferNoSoundEffects: Bool,
        preferSleepVersion: Bool = false
    ) -> [[Int]] {
        analyzeAudioPaths(in: tree, formatOrder: formatOrder,
                          preferNoSoundEffects: preferNoSoundEffects,
                          preferSleepVersion: preferSleepVersion).paths
    }

    struct AudioSelectionAnalysis {
        let paths: [[Int]]
        /// 子树缓存未命中的分析次数，用于检测随目录深度出现的重复计算。
        let subtreeAnalyses: Int
    }

    static func analyzeAudioPaths(in tree: [TrackNode], formatOrder: [String],
                                  preferNoSoundEffects: Bool,
                                  preferSleepVersion: Bool = false) -> AudioSelectionAnalysis {
        let order = audioFormatOrder(from: formatOrder.joined(separator: ","))
        let priority = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($0.element, $0.offset) })
        let memo = SelectionMemo()
        var selected: [[Int]] = []
        collectSelected(tree, priority: priority, into: &selected,
                        preferNoSoundEffects: preferNoSoundEffects,
                        preferSleepVersion: preferSleepVersion, memo: memo)
        return AudioSelectionAnalysis(paths: selected, subtreeAnalyses: memo.subtreeAnalyses)
    }

    // 格式替换仍占用原分组的首个位置，以保持曲序。
    private static func collectSelected(
        _ nodes: [TrackNode],
        priority: [String: Int],
        into selected: inout [[Int]],
        directoryPath: [Int] = [],
        preserving requestedPath: [Int]? = nil,
        includeSubdirectories: Bool = true,
        preferNoSoundEffects: Bool = false,
        preferSleepVersion: Bool = false,
        inheritedVariant: AudioVariant = AudioVariant(),
        memo: SelectionMemo
    ) {
        let key = AnalysisKey(path: directoryPath, inherited: inheritedVariant)
        let cacheable = includeSubdirectories && requestedPath == nil
        if cacheable, let cached = memo.selections[key] {
            selected.append(contentsOf: cached)
            return
        }
        let start = selected.count
        defer {
            if cacheable { memo.selections[key] = Array(selected.dropFirst(start)) }
        }
        memo.subtreeAnalyses += 1
        let folders = includeSubdirectories
            ? Set(preferredFolderIndices(in: nodes, priority: priority,
                                         preferNoSoundEffects: preferNoSoundEffects,
                                         preferSleepVersion: preferSleepVersion,
                                         inheritedVariant: inheritedVariant,
                                         directoryPath: directoryPath, memo: memo))
            : []
        var groupIndices: [String: Int] = [:]
        var groups: [[Int]] = []
        for (index, node) in nodes.enumerated() where node.isAudio {
            let stem = normalizedAudioStem(node)
            guard !stem.isEmpty else { continue }
            if let groupIndex = groupIndices[stem] {
                groups[groupIndex].append(index)
            } else {
                groupIndices[stem] = groups.count
                groups.append([index])
            }
        }
        let ambiguousExternal = ambiguousExternalStems(in: nodes)

        var emittedGroups = Set<Int>()
        for (index, node) in nodes.enumerated() {
            if node.isFolder {
                if includeSubdirectories, folders.contains(index), let children = node.children {
                    collectSelected(children, priority: priority, into: &selected,
                                    directoryPath: directoryPath + [index],
                                    preferNoSoundEffects: preferNoSoundEffects,
                                    preferSleepVersion: preferSleepVersion,
                                    inheritedVariant: memo.version(node.title)?.variant.overlaying(inheritedVariant) ?? inheritedVariant,
                                    memo: memo)
                }
            } else if node.isAudio {
                let stem = normalizedAudioStem(node)
                if stem.isEmpty {
                    selected.append(directoryPath + [index])
                    continue
                }
                if ambiguousExternal.contains(stem) {
                    selected.append(directoryPath + [index])
                    continue
                }
                guard let groupIndex = groupIndices[stem],
                      !emittedGroups.contains(groupIndex) else { continue }
                emittedGroups.insert(groupIndex)
                if let winner = groups[groupIndex].first(where: { directoryPath + [$0] == requestedPath })
                    ?? groups[groupIndex].min(by: { lhs, rhs in
                    priority[nodes[lhs].fileExtension, default: Int.max]
                        < priority[nodes[rhs].fileExtension, default: Int.max]
                }) {
                    selected.append(directoryPath + [winner])
                }
            }
        }
    }

    /// 单曲点击只选直接父目录的音频；明确点击的版本优先，其余同名轨道按格式偏好去重。
    /// 返回原树路径，后续取轨不得再按 hash 在整部作品中反查。
    static func siblingAudioPaths(
        in tree: [TrackNode],
        for requestedPath: [Int],
        formatOrder: [String]
    ) -> [[Int]] {
        let directoryPath = Array(requestedPath.dropLast())
        guard let requested = TrackNode.node(at: requestedPath, in: tree), requested.isAudio,
              let siblings = TrackNode.nodes(at: directoryPath, in: tree) else { return [] }
        let order = audioFormatOrder(from: formatOrder.joined(separator: ","))
        let priority = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($0.element, $0.offset) })
        var selected: [[Int]] = []
        collectSelected(siblings, priority: priority, into: &selected,
                        directoryPath: directoryPath, preserving: requestedPath,
                        includeSubdirectories: false, memo: SelectionMemo())
        return selected
    }

    /// 仅跨过唯一可播放目录或明确的等价版本组；多碟、章节与未知目录停在共同父层。
    static func preferredDirectoryPath(
        in tree: [TrackNode],
        formatOrder: [String],
        preferNoSoundEffects: Bool,
        preferSleepVersion: Bool = false
    ) -> [Int] {
        let order = audioFormatOrder(from: formatOrder.joined(separator: ","))
        let priority = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($0.element, $0.offset) })
        let memo = SelectionMemo()
        var siblings = tree
        var path: [Int] = []
        var variant = AudioVariant()
        while !siblings.contains(where: \.isAudio) {
            let folders = preferredFolderIndices(in: siblings, priority: priority,
                                                 preferNoSoundEffects: preferNoSoundEffects,
                                                 preferSleepVersion: preferSleepVersion,
                                                 inheritedVariant: variant,
                                                 directoryPath: path, memo: memo)
            guard folders.count == 1, let index = folders.first else { break }
            path.append(index)
            variant = memo.version(siblings[index].title)?.variant.overlaying(variant) ?? variant
            siblings = siblings[index].children ?? []
        }
        return path
    }

    private static func preferredFolderIndices(
        in siblings: [TrackNode],
        priority: [String: Int],
        preferNoSoundEffects: Bool,
        preferSleepVersion: Bool,
        inheritedVariant: AudioVariant,
        directoryPath: [Int],
        memo: SelectionMemo
    ) -> [Int] {
        let key = AnalysisKey(path: directoryPath, inherited: inheritedVariant)
        if let cached = memo.folders[key] { return cached }
        var result: [Int] = []
        defer { memo.folders[key] = result }
        memo.subtreeAnalyses += 1
        let folders = siblings.indices.filter {
            siblings[$0].isFolder && !siblings[$0].flattenAudio().isEmpty
        }
        guard folders.count > 1 else { result = folders; return result }
        var versions: [Int: FolderVersion] = [:]
        var signatures: [Int: Set<String>] = [:]
        var profiles: [Int: [AudioProfile]] = [:]
        for index in folders {
            let folderPath = directoryPath + [index]
            guard let version = memo.version(siblings[index].title),
                  let signature = audioSignature(siblings[index].children ?? [], priority: priority,
                                                 preferNoSoundEffects: preferNoSoundEffects,
                                                 preferSleepVersion: preferSleepVersion,
                                                 inheritedVariant: version.variant.overlaying(inheritedVariant),
                                                 directoryPath: folderPath, memo: memo) else { continue }
            versions[index] = version
            signatures[index] = signature
            profiles[index] = audioProfiles(in: siblings[index], priority: priority,
                                            preferNoSoundEffects: preferNoSoundEffects,
                                            preferSleepVersion: preferSleepVersion,
                                            inheritedVariant: inheritedVariant,
                                            folderPath: folderPath, memo: memo)
        }
        var retained = Set(folders)
        for index in folders where retained.contains(index) {
            guard let version = versions[index], let signature = signatures[index] else { continue }
            let equivalent = folders.filter { candidate in
                retained.contains(candidate) && versions[candidate]?.family == version.family
                    && signatures[candidate] == signature
            }
            guard equivalent.count > 1 else { continue }
            // 相同版本描述无法证明目录互为副本，必须保留整组。
            let candidates = equivalent.compactMap { index -> (index: Int, profile: [AudioProfile])? in
                guard let profile = profiles[index], !profile.isEmpty else { return nil }
                return (index, profile)
            }
            guard candidates.count == equivalent.count else { continue }
            // 曲目总数不能证明各碟覆盖一致；相对路径必须连同重复次数一致。
            guard Set(candidates.map { $0.profile.map(\.contentPath) }).count == 1 else { continue }
            let identities = candidates.map(\.profile)
            guard Set(identities).count == identities.count else { continue }
            let ranked = candidates.map {
                (index: $0.index, rank: preferredRank($0.profile, priority: priority,
                                               preferNoSoundEffects: preferNoSoundEffects,
                                               preferSleepVersion: preferSleepVersion))
            }
            guard let best = ranked.min(by: { $0.rank.precedes($1.rank) }),
                  ranked.filter({ !$0.rank.precedes(best.rank) && !best.rank.precedes($0.rank) }).count == 1
            else { continue }
            let winner = best.index
            for candidate in equivalent where candidate != winner { retained.remove(candidate) }
        }
        result = folders.filter { retained.contains($0) }
        return result
    }

    private struct AnalysisKey: Hashable {
        let path: [Int]
        let inherited: AudioVariant
    }

    /// 单次选择或导航的分析缓存，避免深层版本目录被重复展开。
    /// 缓存不得跨调用共享，否则文件树或偏好更新后会使用旧结果。
    private final class SelectionMemo {
        struct Signature { let value: Set<String>? }
        struct Version { let value: FolderVersion? }
        var selections: [AnalysisKey: [[Int]]] = [:]
        var folders: [AnalysisKey: [Int]] = [:]
        var signatures: [AnalysisKey: Signature] = [:]
        var profiles: [AnalysisKey: [AudioProfile]] = [:]
        var versions: [String: Version] = [:]
        var subtreeAnalyses = 0

        func version(_ title: String) -> FolderVersion? {
            if let cached = versions[title] { return cached.value }
            let value = TrackSelectionPolicy.folderVersion(title)
            versions[title] = Version(value: value)
            return value
        }
    }

    private struct FolderVersion {
        let variant: AudioVariant
        let family: String
    }

    private struct AudioVariant: Hashable {
        var noSoundEffects: Bool? = nil
        var noiseReduced: Bool? = nil
        var backgroundVoiceRemoved: Bool? = nil
        var backgroundMusicRemoved: Bool? = nil
        var ambienceRemoved: Bool? = nil
        var sleepPresentation: Bool? = nil

        func overlaying(_ parent: AudioVariant) -> AudioVariant {
            AudioVariant(noSoundEffects: noSoundEffects ?? parent.noSoundEffects,
                         noiseReduced: noiseReduced ?? parent.noiseReduced,
                         backgroundVoiceRemoved: backgroundVoiceRemoved ?? parent.backgroundVoiceRemoved,
                         backgroundMusicRemoved: backgroundMusicRemoved ?? parent.backgroundMusicRemoved,
                         ambienceRemoved: ambienceRemoved ?? parent.ambienceRemoved,
                         sleepPresentation: sleepPresentation ?? parent.sleepPresentation)
        }
    }

    private struct AudioProfile: Hashable {
        let contentPath: String
        let format: String
        let noSoundEffects: Bool
        let noiseReduced: Bool
        let backgroundVoiceRemoved: Bool
        let backgroundMusicRemoved: Bool
        let ambienceRemoved: Bool
        let sleepPresentation: Bool

        static let processingKeyPaths: [KeyPath<AudioProfile, Bool>] = [
            \.noiseReduced, \.backgroundVoiceRemoved, \.backgroundMusicRemoved, \.ambienceRemoved
        ]

        var processingFlags: [Bool] {
            Self.processingKeyPaths.map { self[keyPath: $0] } + [sleepPresentation]
        }

        func precedes(_ other: AudioProfile) -> Bool {
            if contentPath != other.contentPath { return contentPath < other.contentPath }
            if format != other.format { return format < other.format }
            let flags = [noSoundEffects] + processingFlags
            let otherFlags = [other.noSoundEffects] + other.processingFlags
            return flags.map { $0 ? 1 : 0 }.lexicographicallyPrecedes(otherFlags.map { $0 ? 1 : 0 })
        }
    }

    private struct FolderRank {
        let dimensions: [[Int]]

        func precedes(_ other: FolderRank) -> Bool {
            for (lhs, rhs) in zip(dimensions, other.dimensions) where lhs != rhs {
                return lhs.lexicographicallyPrecedes(rhs)
            }
            return false
        }
    }

    // 序号和本篇包装只有在其余内容均可识别时才是元信息，章节余词必须保留。
    private static func folderVersion(_ title: String) -> FolderVersion? {
        var name = title.folding(options: .widthInsensitive, locale: Locale(identifier: "en_US_POSIX")).lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "[]()【】★☆●◆!")))
        let ordinal = name.range(of: #"^\s*(?:\d+[\s_.:。、-]*|[a-z][\s_.:-]+)"#, options: .regularExpression)
        let prefix = ordinal.map { String(name[$0]) } ?? ""
        if let ordinal { name.removeSubrange(ordinal) }
        _ = consumeLabel(FolderLabels.versionSuffix, from: &name)
        let hasQualityLabel = consumeLabel(FolderLabels.quality, from: &name)
        name = separateCompactVersionLabels(in: name)

        let formats = defaultAudioFormats.filter {
            consumeLabel("(?<![a-z0-9])\($0)(?![a-z0-9])", from: &name)
        }
        guard formats.count <= 1 else { return nil }
        let reduced = consumeLabel(FolderLabels.noiseReduced, from: &name)
        let unedited = consumeLabel(FolderLabels.unedited, from: &name)
        let voiceOnly = consumeLabel(FolderLabels.voiceOnly, from: &name)
        let fullEffects = consumeLabel(#"全音效演出"#, from: &name)
        let shared = consumeSharedComponents(from: &name)
        var components: [AudioComponent: Bool] = [:]
        for component in AudioComponent.allCases {
            let removed = consumeLabel(FolderLabels.removed(component), from: &name)
                || shared.removed.contains(component) || (component == .effects && voiceOnly)
            let present = consumeLabel(FolderLabels.present(component), from: &name)
                || shared.present.contains(component) || (component == .effects && fullEffects)
            guard !(removed && present) else { return nil }
            if removed || present { components[component] = removed }
        }
        guard !(reduced && unedited) else { return nil }

        // “版”可能属于“原版音效”等完整标签，提前移除会破坏目录内容身份。
        _ = consumeLabel("版", from: &name)
        let content = canonicalFolderFamily(name)
        let mainWrapper = ["本編", "本篇", "音声"].contains(content)
        let presentation = presentationVersion(content, hasExplicitComponents: components[.effects] != nil || components[.backgroundMusic] != nil)
        let recognized = !formats.isEmpty || hasQualityLabel || reduced || unedited || !components.isEmpty || presentation != nil
        guard recognized || mainWrapper else { return nil }
        let family = content.isEmpty || mainWrapper || presentation != nil ? "" : canonicalFolderFamily(prefix + name)
        return FolderVersion(variant: AudioVariant(noSoundEffects: components[.effects],
                                                   noiseReduced: reduced ? true : (unedited ? false : nil),
                                                   backgroundVoiceRemoved: components[.backgroundVoice],
                                                   backgroundMusicRemoved: components[.backgroundMusic],
                                                   ambienceRemoved: components[.ambience], sleepPresentation: presentation),
                             family: family)
    }

    // 身份判断与优先级必须基于同一组选中音轨，且每首音轨继承其完整目录路径的属性。
    private static func audioProfiles(in folder: TrackNode, priority: [String: Int],
                                      preferNoSoundEffects: Bool,
                                      preferSleepVersion: Bool,
                                      inheritedVariant: AudioVariant,
                                      folderPath: [Int], memo: SelectionMemo) -> [AudioProfile] {
        let key = AnalysisKey(path: folderPath, inherited: inheritedVariant)
        if let cached = memo.profiles[key] { return cached }
        memo.subtreeAnalyses += 1
        let children = folder.children ?? []
        let folderVariant = memo.version(folder.title)?.variant.overlaying(inheritedVariant) ?? inheritedVariant
        var paths: [[Int]] = []
        collectSelected(children, priority: priority, into: &paths, directoryPath: folderPath,
                        preferNoSoundEffects: preferNoSoundEffects,
                        preferSleepVersion: preferSleepVersion,
                        inheritedVariant: folderVariant, memo: memo)
        let result: [AudioProfile] = paths.compactMap { path in
            var siblings = children
            var variant = folderVariant
            var components: [String] = []
            for index in path.dropFirst(folderPath.count) {
                guard siblings.indices.contains(index) else { return nil }
                let node = siblings[index]
                if node.isAudio {
                    components.append(normalizedAudioStem(node))
                    return AudioProfile(contentPath: components.joined(separator: "/"), format: node.fileExtension,
                                        noSoundEffects: variant.noSoundEffects == true, noiseReduced: variant.noiseReduced == true,
                                        backgroundVoiceRemoved: variant.backgroundVoiceRemoved == true,
                                        backgroundMusicRemoved: variant.backgroundMusicRemoved == true,
                                        ambienceRemoved: variant.ambienceRemoved == true,
                                        sleepPresentation: variant.sleepPresentation == true)
                }
                if let version = memo.version(node.title) {
                    variant = version.variant.overlaying(variant)
                    if !version.family.isEmpty { components.append(version.family) }
                } else {
                    components.append(node.title.lowercased())
                }
                siblings = node.children ?? []
            }
            return nil
        }.sorted { $0.precedes($1) }
        memo.profiles[key] = result
        return result
    }

    private static func preferredRank(_ profiles: [AudioProfile], priority: [String: Int],
                                      preferNoSoundEffects: Bool,
                                      preferSleepVersion: Bool) -> FolderRank {
        // 单张碟的优选版本不能代表整部作品，比较必须覆盖全部曲目的属性分布。
        var dimensions = [profiles.map { $0.noSoundEffects == preferNoSoundEffects ? 0 : 1 },
                          profiles.map { priority[$0.format, default: Int.max] }]
        // 助眠版本偏好可按用户开关反转，未开启时沿用通常演出优先。
        dimensions += AudioProfile.processingKeyPaths.map { keyPath in profiles.map { $0[keyPath: keyPath] ? 1 : 0 } }
        dimensions.append(profiles.map { $0.sleepPresentation == preferSleepVersion ? 0 : 1 })
        return FolderRank(dimensions: dimensions.map { $0.sorted(by: >) })
    }

    // 仅完整覆盖相同相对曲目的目录可互为版本；额外曲目或章节差异必须阻止折叠。
    private static func audioSignature(_ nodes: [TrackNode], priority: [String: Int],
                                       preferNoSoundEffects: Bool,
                                       preferSleepVersion: Bool,
                                       inheritedVariant: AudioVariant,
                                       directoryPath: [Int], memo: SelectionMemo) -> Set<String>? {
        let key = AnalysisKey(path: directoryPath, inherited: inheritedVariant)
        if let cached = memo.signatures[key] { return cached.value }
        memo.subtreeAnalyses += 1
        let result = computeAudioSignature(nodes, priority: priority, preferNoSoundEffects: preferNoSoundEffects,
                                           preferSleepVersion: preferSleepVersion,
                                           inheritedVariant: inheritedVariant, directoryPath: directoryPath, memo: memo)
        memo.signatures[key] = SelectionMemo.Signature(value: result)
        return result
    }

    private static func computeAudioSignature(_ nodes: [TrackNode], priority: [String: Int],
                                              preferNoSoundEffects: Bool,
                                              preferSleepVersion: Bool,
                                              inheritedVariant: AudioVariant,
                                              directoryPath: [Int], memo: SelectionMemo) -> Set<String>? {
        guard ambiguousExternalStems(in: nodes).isEmpty else { return nil }
        var result = Set<String>()
        var seenVersions: [String: Set<[AudioProfile]>] = [:]
        var versionFamilySignatures: [String: Set<String>] = [:]
        var seenOtherFolders = Set<String>()
        for (index, node) in nodes.enumerated() {
            if node.isAudio {
                let stem = normalizedAudioStem(node)
                guard !stem.isEmpty else { return nil }
                result.insert(stem)
            } else if node.isFolder {
                guard let children = audioSignature(node.children ?? [], priority: priority,
                                                    preferNoSoundEffects: preferNoSoundEffects,
                                                    preferSleepVersion: preferSleepVersion,
                                                    inheritedVariant: memo.version(node.title)?.variant.overlaying(inheritedVariant) ?? inheritedVariant,
                                                    directoryPath: directoryPath + [index], memo: memo)
                else { return nil }
                guard !children.isEmpty else { continue }
                let family: String
                if let version = memo.version(node.title) {
                    family = version.family
                    // 先合并不同版本的集合会隐藏额外曲目，导致外层目录被误判等价。
                    if let previous = versionFamilySignatures[family], previous != children { return nil }
                    versionFamilySignatures[family] = children
                    let identity = audioProfiles(in: node, priority: priority, preferNoSoundEffects: preferNoSoundEffects,
                                                 preferSleepVersion: preferSleepVersion,
                                                 inheritedVariant: inheritedVariant, folderPath: directoryPath + [index], memo: memo)
                    guard seenVersions[family, default: []].insert(identity).inserted else { return nil }
                } else {
                    family = node.title.lowercased()
                    guard seenOtherFolders.insert(family).inserted else { return nil }
                }
                result.formUnion(children.map { family.isEmpty ? $0 : family + "/" + $0 })
            }
        }
        return result
    }

    private enum AudioComponent: CaseIterable, Hashable {
        case effects, backgroundVoice, backgroundMusic, ambience

        var pattern: String {
            switch self {
            case .effects: return #"(?:se|sfx|sound[\s_-]+effects?|音效|効果音|效果音)"#
            case .backgroundVoice: return "bgv"
            case .backgroundMusic: return "bgm"
            case .ambience: return "(?:ambient|ambience|環境音|环境音)"
            }
        }
    }

    /// 声部标签语法；否定作用域限定在对应声部或显式连接的声部组内。
    private enum FolderLabels {
        static let separator = #"[\s_\[\]()【】:-]*"#
        static let negativePrefix = #"(?:no|non|without|wo|w/o|无|無|去|剔除|消)"#
        static let negativeSuffix = #"(?:なし|無し|无|無|抜き|抜|カット|オミット|cut|less|off)"#
        static let positiveSuffix = #"(?:あり|有り|有|入り|入|付き|つき|on)"#
        static let noiseReduced = #"(?<![a-z])(?:reduced[\s_-]+noise|noise[\s_-]+(?:red\.?|cut)|nr|de[\s_-]*noised)(?![a-z])|ノイズ除去|去底噪"#
        static let unedited = #"(?<![a-z])(?:unedited|raw[\s_-]+audio)(?![a-z])|生音"#
        static let voiceOnly = #"(?<![a-z])(?:voice[\s_-]*only|vocal[\s_-]*only)(?![a-z])|ボイスのみ|声のみ|純声|纯声|纯人声|纯语音|人声纯享"#
        static let versionSuffix = #"(?<![a-z])(?:ver\.?|version|format)(?![a-z])|格式"#
        static let quality = #"\d+(?:\.\d+)?\s*(?:bits?|k?hz|kbps|kbit/s)|(?<![a-z0-9])\d+k(?:\d+b)?(?![a-z0-9])|(?<![a-z])(?:hi[\s_-]*res|high[\s_-]*resolution|vbr|portable)(?![a-z])|ハイレゾ|携帯向け|スマホ用|高音质|高音質|高解析|便携"#

        static func removed(_ component: AudioComponent) -> String {
            let label = component.pattern
            return "(?<![a-z])(?:\(negativePrefix)\(separator)\(label)|\(label)\(separator)\(negativeSuffix))(?![a-z])|(?<![a-z])\(label)[\\s_]*-(?=$|[\\s_\\[\\]()【】])"
        }

        static func present(_ component: AudioComponent) -> String {
            if component == .ambience {
                return "(?<![a-z])(?:(?:with|w|含|带|帶|有)\(separator)\(component.pattern)|\(component.pattern)\(separator)\(positiveSuffix))(?![a-z])"
            }
            return "(?<![a-z])(?:(?:with|w|含|带|帶|有|原版)\(separator))?\(component.pattern)(?:\(separator)\(positiveSuffix)|[\\s_]*\\+)?(?![a-z])"
        }
    }

    private static func consumeSharedComponents(from title: inout String) -> (removed: Set<AudioComponent>, present: Set<AudioComponent>) {
        let component = "(?:" + AudioComponent.allCases.map(\.pattern).joined(separator: "|") + ")"
        let group = component + "(?:\\s*[_・+&/]+\\s*" + component + ")+"
        var removed = Set<AudioComponent>()
        var present = Set<AudioComponent>()
        for (suffix, isRemoved) in [(FolderLabels.negativeSuffix, true), (FolderLabels.positiveSuffix, false)] {
            let pattern = "(?<![a-z])\(group)\(FolderLabels.separator)\(suffix)(?![a-z])"
            while let range = title.range(of: pattern, options: .regularExpression) {
                let label = String(title[range])
                for item in AudioComponent.allCases where label.range(of: item.pattern, options: .regularExpression) != nil {
                    if isRemoved { removed.insert(item) } else { present.insert(item) }
                }
                title.replaceSubrange(range, with: " ")
            }
        }
        return (removed, present)
    }

    /// 以下词元来自音源侧的目录名，不是界面文案，禁止本地化或翻译。
    private static let fullMixTokens: Set<String> = ["fullmix", "フル演出", "通常演出"]
    private static let standardVersionTokens: Set<String> = ["通常"]
    private static let sleepVersionTokens: Set<String> = ["安眠", "安眠特化", "安眠用", "睡眠", "睡眠特化", "睡眠用"]

    private static func presentationVersion(_ content: String, hasExplicitComponents: Bool) -> Bool? {
        if fullMixTokens.contains(content) { return false }
        guard hasExplicitComponents else { return nil }
        if standardVersionTokens.contains(content) { return false }
        if sleepVersionTokens.contains(content) { return true }
        return nil
    }

    // 仅完整的已知词元组合允许补边界，避免将 Noise 或章节文字拆成版本标签。
    private static func separateCompactVersionLabels(in title: String) -> String {
        let format = "(?:" + defaultAudioFormats.joined(separator: "|") + ")"
        let effects = #"(?:(?:no|non|without|wo|with|w)(?:se|sfx)|(?:se|sfx)(?:cut|less|off|on)?)"#
        return title
            .replacingOccurrences(of: "(?<![a-z0-9])(\(format))(\(effects))(?![a-z0-9])",
                                  with: "$1 $2", options: .regularExpression)
            .replacingOccurrences(of: "(?<![a-z0-9])(\(effects))(\(format))(?![a-z0-9])",
                                  with: "$1 $2", options: .regularExpression)
    }

    private static func consumeLabel(_ pattern: String, from title: inout String) -> Bool {
        guard title.range(of: pattern, options: .regularExpression) != nil else { return false }
        title = title.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        return true
    }

    private static func canonicalFolderFamily(_ title: String) -> String {
        title.replacingOccurrences(of: #"[\s_\[\]()【】.:。、/+-]+"#, with: "", options: .regularExpression)
    }

    private static func normalizedAudioStem(_ node: TrackNode) -> String {
        // 外部来源保留 Unicode 标识后再进行规范化分组，避免过早转小写导致同名冲突。
        let title = node.sourceTrackMount == nil ? node.title : ExternalSourceIdentity.keyComponent(node.title)
        return (title as NSString).deletingPathExtension.lowercased()
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: "-", with: "")
    }

    /// 同格式有不同真实文件时，无法可靠推断哪个多格式副本属于哪一轨；保留整个歧义组。
    private static func ambiguousExternalStems(in nodes: [TrackNode]) -> Set<String> {
        var formatsByStem: [String: [String: SourceTrackMount]] = [:]
        var ambiguous = Set<String>()
        for node in nodes where node.isAudio {
            guard let mount = node.sourceTrackMount else { continue }
            let stem = normalizedAudioStem(node)
            let format = node.fileExtension
            if let previous = formatsByStem[stem]?[format], previous != mount {
                ambiguous.insert(stem)
            }
            formatsByStem[stem, default: [:]][format] = mount
        }
        return ambiguous
    }
}
