import Foundation

/// 先处理压缩包名边界，最终身份仍由现有严格规则决定。
enum SubtitleRJ {
    private static let expression = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z\p{N}])RJ(?:[0-9]{8}|[0-9]{6})(?![A-Za-z\p{N}])"#,
        options: .caseInsensitive
    )

    static func normalized(_ value: String?) -> String? { BlockRule.normalizedRJ(value) }

    static func extract(from text: String) -> [String] {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        let identities = expression.matches(in: text, range: range).compactMap { match -> String? in
            guard let range = Range(match.range, in: text) else { return nil }
            return normalized(String(text[range]))
        }
        return Array(Set(identities)).sorted()
    }

    /// 只有含一个 RJ 且其余部分都是分隔符的目录名，才算明确包装层。
    static func isPureWrapper(_ component: String) -> Bool {
        let value = removingArchiveExtension(component)
        guard extract(from: value).count == 1 else { return false }
        let range = NSRange(value.startIndex..<value.endIndex, in: value)
        let remainder = expression.stringByReplacingMatches(in: value, range: range, withTemplate: "")
        return remainder.trimmingCharacters(in: .whitespacesAndNewlines
            .union(CharacterSet(charactersIn: "[](){}【】（）_-"))).isEmpty
    }

    static func removingArchiveExtension(_ component: String) -> String {
        let ns = component as NSString
        return ["zip", "7z", "rar"].contains(ns.pathExtension.lowercased()) ? ns.deletingPathExtension : component
    }
}

enum SubtitleGrouping {
    static func packageScopeIdentity(_ packageName: String) -> [String] {
        let identities = SubtitleRJ.extract(from: packageName)
        return inheritsUnconfirmedPackageScope(packageName) ? identities + [packageName.precomposedStringWithCanonicalMapping] : identities
    }

    static func inheritsUnconfirmedPackageScope(_ packageName: String) -> Bool {
        SubtitleRJ.extract(from: packageName).count == 1 && !SubtitleRJ.isPureWrapper(packageName)
    }

    static func group(path: String, packageName: String) -> SubtitleEntryGrouping {
        let components = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard let fileName = components.last, !fileName.isEmpty else {
            return SubtitleEntryGrouping(scopePath: path, sourceID: nil, relativeTrackPath: path,
                                         issue: "条目没有有效文件名。")
        }
        let fileIDs = SubtitleRJ.extract(from: fileName)
        let ancestors = Array(components.dropLast())
        let closestScope = ancestors.indices.reversed().first { !SubtitleRJ.extract(from: ancestors[$0]).isEmpty }
        if let scopeIndex = closestScope {
            let ids = SubtitleRJ.extract(from: ancestors[scopeIndex])
            let scopePath = components.prefix(scopeIndex + 1).joined(separator: "/")
            guard ids.count == 1 else {
                return unresolved(path: path, scope: fileIDs.isEmpty ? scopePath : path,
                                  reason: "同一作品目录包含多个 RJ，需手动关联。")
            }
            guard fileIDs.isEmpty || fileIDs == ids else {
                return unresolved(path: path, scope: path, reason: "字幕文件名与最近作品目录的 RJ 冲突，需手动关联。")
            }
            // 仅保留位于作品 RJ 目录外层的显式版本/分碟/语言/角色目录，跳过纯整合包或分类包装层。
            let inheritedDirectories = ancestors.prefix(scopeIndex).filter {
                SubtitleRJ.extract(from: $0).isEmpty
                    && SubtitleRJ.removingArchiveExtension($0) == $0
                    && SubtitleMatching.isInheritedWorkBoundaryDirectory($0)
            }
            var relative = Array(inheritedDirectories)
            // 即使与 RJ 同目录，也不能丢弃版本或分碟信息。
            if !SubtitleRJ.isPureWrapper(ancestors[scopeIndex]) {
                relative.append(SubtitleRJ.removingArchiveExtension(ancestors[scopeIndex]))
            }
            relative.append(contentsOf: components.dropFirst(scopeIndex + 1))
            return SubtitleEntryGrouping(scopePath: scopePath, sourceID: ids[0],
                                         relativeTrackPath: relative.joined(separator: "/"), issue: nil)
        }

        let outerIDs = SubtitleRJ.extract(from: packageName)
        guard fileIDs.count <= 1, outerIDs.count <= 1 else {
            return unresolved(path: path, scope: fileIDs.isEmpty ? "" : path,
                              reason: "同一来源作用域包含多个 RJ，需手动关联。")
        }
        if let fileID = fileIDs.first, let outerID = outerIDs.first, fileID != outerID {
            return unresolved(path: path, scope: path, reason: "字幕文件名与外层压缩包的 RJ 冲突，需手动关联。")
        }
        let sourceID = fileIDs.first ?? outerIDs.first
        return SubtitleEntryGrouping(scopePath: "", sourceID: sourceID,
                                     relativeTrackPath: path,
                                     issue: sourceID == nil ? "未检测到 RJ，字幕已保存，等待关联作品。" : nil)
    }

    private static func unresolved(path: String, scope: String, reason: String) -> SubtitleEntryGrouping {
        SubtitleEntryGrouping(scopePath: scope, sourceID: nil, relativeTrackPath: path, issue: reason)
    }
}

struct SubtitlePathCandidate: Hashable, Sendable {
    let id: String
    let path: [String]
    var scopeID: String?
}

struct SubtitleMatchLookupIndex: Sendable {
    private struct WorkKey: Hashable, Sendable {
        let catalogueID: String
        let workID: Int
    }

    private let groupsByWork: [WorkKey: [SubtitleWorkGroup]]
    private let groupsByRJ: [String: [SubtitleWorkGroup]]
    private let externalConflictRJs: Set<String>
    private let entriesByGroupID: [String: [SubtitleLibraryEntry]]
    let assetsByID: [String: SubtitleLibraryAsset]
    let packageNames: [String: String]

    init(snapshot: SubtitleLibrarySnapshot) {
        var byWork: [WorkKey: [SubtitleWorkGroup]] = [:]
        var byRJ: [String: [SubtitleWorkGroup]] = [:]
        for group in snapshot.groups {
            if let work = group.resolvedWork {
                byWork[WorkKey(catalogueID: work.catalogueID, workID: work.workID), default: []].append(group)
                if SubtitleMatching.supportsLocalLibraryCatalogue(work.catalogueID),
                   let rj = SubtitleRJ.normalized(work.sourceID) {
                    byRJ[rj, default: []].append(group)
                }
            } else if group.recognitionIssue == nil, let rj = group.detectedSourceID {
                byRJ[rj, default: []].append(group)
            }
        }
        groupsByWork = byWork
        groupsByRJ = byRJ
        externalConflictRJs = Set(snapshot.verifiedWorks.compactMap { work in
            guard !SubtitleMatching.supportsLocalLibraryCatalogue(work.catalogueID) else { return nil }
            return SubtitleRJ.normalized(work.sourceID)
        })
        entriesByGroupID = Dictionary(grouping: snapshot.entries, by: \.groupID)
        assetsByID = Dictionary(snapshot.assets.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        packageNames = Dictionary(snapshot.packages.map { ($0.id, $0.fileName) }, uniquingKeysWith: { first, _ in first })
    }

    func candidateGroups(for context: SubtitleTrackContext) -> [SubtitleWorkGroup] {
        var result = groupsByWork[WorkKey(catalogueID: context.catalogueID, workID: context.workID)] ?? []
        var seen = Set(result.map(\.id))
        guard SubtitleMatching.supportsLocalLibraryCatalogue(context.catalogueID),
              let normalizedRJ = SubtitleRJ.normalized(context.sourceID),
              !externalConflictRJs.contains(normalizedRJ) else { return result }
        for group in groupsByRJ[normalizedRJ] ?? [] where !seen.contains(group.id) {
            if let resolved = group.resolvedWork {
                guard SubtitleMatching.supportsLocalLibraryCatalogue(resolved.catalogueID),
                      SubtitleRJ.normalized(resolved.sourceID) == normalizedRJ else { continue }
            }
            seen.insert(group.id)
            result.append(group)
        }
        return result
    }

    func entries(for groups: [SubtitleWorkGroup]) -> [SubtitleLibraryEntry] {
        var result: [SubtitleLibraryEntry] = []
        for group in groups {
            if let list = entriesByGroupID[group.id] {
                result.append(contentsOf: list)
            }
        }
        return result
    }
}

/// 远程和本地字幕共用此规则；相似度不能单独触发自动选择。
enum SubtitleMatching {
    static let ruleVersion = 5
    private static let subtitleExtensions = Set(["lrc", "srt", "vtt", "txt"])
    private static let audioExtensions = Set(["mp3", "wav", "flac", "m4a", "aac", "opus", "ogg", "aiff", "aif", "wma"])
    private static let subtitleWrapperDirectories = Set([
        "字幕", "subtitles", "subtitle", "lyrics", "lrc", "srt", "vtt", "ass",
        "字幕文件", "台本", "台詞", "台词", "脚本", "歌词"
    ])
    private static let neutralAudioContainerDirectories = Set([
        "本編", "本编", "音声", "ボイス", "voice", "tracks", "track"
    ])
    private static let discExpression = try! NSRegularExpression(pattern: #"^(?:cd|disc|disk)[\s_-]*([0-9]+)$"#)
    private static let bundleCountExpression = try! NSRegularExpression(pattern: #"\[[0-9]+\s*部\]"#)
    private static let pureDateExpression = try! NSRegularExpression(pattern: #"^20[0-9]{2}(?:[-_.]?[0-9]{2}){1,2}$"#)
    private static let archiveBundleKeywords = ["整合包", "前置包", "补丁包", "合集", "字幕包"]
    private static let workBoundaryTokens = Set([
        "se", "nose", "secut", "seあり", "seなし", "se有り", "se無し",
        "ja", "jp", "zh", "cn", "en", "ko", "kr",
        "中文", "汉化", "简中", "繁中", "日文", "原版", "双语", "cd", "disc", "disk"
    ])
    private static let seWithTokens = Set(["se", "seあり", "se有り", "效果音", "音效"])
    private static let seWithoutTokens = Set(["nose", "seなし", "se無し", "无音效", "無効果音"])
    private static let languageGroups: [String: String] = [
        "ja": "ja", "jp": "ja", "日文": "ja", "日本語": "ja", "日语": "ja",
        "zh": "zh", "cn": "zh", "中文": "zh", "汉化": "zh", "简中": "zh", "繁中": "zh", "简体": "zh", "繁体": "zh",
        "en": "en", "english": "en", "ko": "ko", "kr": "ko"
    ]
    private static let videoBoundaryKeywords = ["動画", "video", "mp4"]
    private static let talkRoleKeywords = [
        "フリートーク", "フリト", "キャストトーク", "ボーナストーク", "アフタートーク",
        "freetalk", "free talk", "free-talk", "free_talk", "aftertalk", "after talk", "cast talk",
        "自由访谈", "声优访谈", "访谈", "闲聊", "あとがき", "挨拶", "あいさつ", "感言", "感想"
    ]
    private static let bonusRoleKeywords = [
        "omake", "おまけ", "オマケ", "特典", "bonus", "番外"
    ]
    private static let previewRoleKeywords = [
        "trailer", "preview", "teaser", "予告", "试听", "試し聴き", "サンプル", "sample"
    ]

    private enum TrackRole: Hashable {
        case talk, bonus, preview
    }

    private static let formatDirectoryExpression: NSRegularExpression = {
        let formats = audioExtensions.sorted().joined(separator: "|")
        let ordinal = #"(?:[0-9]+[\s._:-]+|\[[0-9]+\][\s._:-]*)?"#
        let separators = #"[\s_.:()\[\]-]"#
        let prefixQualifiers = #"(?:高音質|高音质|無損|无损|音源|音声|音質|音质|lossless|hi[\s-]?res|binaural|バイノーラル)"#
        let suffixQualifiers = #"(?:[0-9]+(?:\.[0-9]+)?\s*(?:bits?|b|k?hz|kbps)|[0-9]+k(?:[0-9]+b)?|vbr|高音質|高音质|無損|无损|音源|音声|音質|音质|lossless|hi[\s-]?res|binaural|バイノーラル|asmr)"#
        return try! NSRegularExpression(
            pattern: "^\(ordinal)(?:\(prefixQualifiers)\(separators)+)?(?:\(formats))(?:\(separators)+\(suffixQualifiers))*\(separators)*$"
        )
    }()

    static func automaticMatch(audioPath: [String], candidates: [SubtitlePathCandidate], audioScopeID: String? = nil) -> String? {
        let matches = matchingCandidateIDs(audioPath: audioPath, candidates: candidates, audioScopeID: audioScopeID)
        if matches.count == 1 { return matches.first }
        guard matches.isEmpty else { return nil }
        if let ordinalMatch = ordinalFallbackMatch(audioPath: audioPath, candidates: candidates, audioScopeID: audioScopeID) {
            return ordinalMatch
        }
        guard audioScopeID == nil else { return nil }
        let uniqueScope = workScopeUniqueMatch(audioPath: audioPath, candidates: candidates).ids
        return uniqueScope.count == 1 ? uniqueScope.first : nil
    }

    private static func matchingCandidateIDs(audioPath: [String], candidates: [SubtitlePathCandidate], audioScopeID: String? = nil) -> Set<String> {
        guard let audio = comparisonPath(audioPath, subtitle: false) else { return [] }
        let comparable = candidates.compactMap { candidate -> (id: String, path: ComparisonPath)? in
            if let audioScopeID, candidate.scopeID != audioScopeID { return nil }
            guard let subtitle = comparisonPath(candidate.path, subtitle: true),
                  subtitle.stem == audio.stem else { return nil }
            return (candidate.id, subtitle)
        }
        let exact = Set(comparable.compactMap { candidate -> String? in
            candidate.path.directories == audio.directories
                && (candidate.path.explicitFormat == nil || candidate.path.explicitFormat == audio.explicitFormat)
                ? candidate.id : nil
        })
        guard exact.isEmpty else { return exact }
        if audio.explicitFormat != nil {
            // 只消去纯格式目录；排序编号和音质标签可不同，版本、分碟与语言目录须保持一致。
            let contentDirectories = audio.contentDirectories
            let formatRelaxed = Set(comparable.compactMap { candidate in
                candidate.path.contentDirectories == contentDirectories ? candidate.id : nil
            })
            if !formatRelaxed.isEmpty { return formatRelaxed }
        }
        // 兼容字幕包装、整合包顶层归档与「RJ + 标题」外壳目录，保留分碟、语言、音效与角色边界。
        let packagedDirectories = audio.packagingDirectories
        let packaged = Set(comparable.compactMap { candidate in
            candidate.path.packagingDirectories == packagedDirectories ? candidate.id : nil
        })
        if !packaged.isEmpty { return packaged }
        // 无目录结构可比时（如单轨文件名），仅在角色一致下做同名收口。
        guard audioPath.count == 1 else { return [] }
        let audioRoles = audio.trackRoles
        return Set(comparable.compactMap { candidate in
            candidate.path.trackRoles == audioRoles ? candidate.id : nil
        })
    }

    /// 跨多格式/外层包装目录的作品级唯一收口：无分碟、版本、语言、格式修饰词和角色冲突时，
    /// 若整个作品下仅有一条唯一同名或唯一同序号字幕，则直接自动绑定。
    private static func workScopeUniqueMatch(audioPath: [String], candidates: [SubtitlePathCandidate])
        -> (ids: Set<String>, ordinalMatched: Bool) {
        guard let audio = comparisonPath(audioPath, subtitle: false) else { return ([], false) }
        guard !audio.hasUnstrippedFormatModifier, !audio.hasVideoBoundary else { return ([], false) }
        let candidatePaths = candidates.compactMap { candidate -> (id: String, path: ComparisonPath)? in
            guard let parsed = comparisonPath(candidate.path, subtitle: true),
                  !parsed.hasUnstrippedFormatModifier,
                  !parsed.hasVideoBoundary else { return nil }
            return (candidate.id, parsed)
        }
        let allDiscs = Set(candidatePaths.compactMap(\.path.discNumber))
        let compatible = candidatePaths.filter { item in
            isScopeCompatible(audio: audio, subtitle: item.path, multiDiscWork: allDiscs.count > 1)
        }
        let stemMatches = Set(compatible.compactMap { item -> String? in
            if item.path.stem == audio.stem { return item.id }
            return nil
        })
        if !stemMatches.isEmpty { return (stemMatches, false) }
        guard let audioOrdinal = trackOrdinal(in: audio.stem) else { return ([], false) }
        let ordinalMatches = Set(compatible.compactMap { item in
            trackOrdinal(in: item.path.stem) == audioOrdinal ? item.id : nil
        })
        return (ordinalMatches, true)
    }

    /// 轨道序号回退：仅当目录层、音轨角色一致且序号唯一对应时生效。
    private static func ordinalFallbackMatch(audioPath: [String], candidates: [SubtitlePathCandidate],
                                             audioScopeID: String? = nil) -> String? {
        guard let audio = comparisonPath(audioPath, subtitle: false),
              let audioOrdinal = trackOrdinal(in: audio.stem) else { return nil }
        let audioRoles = audio.trackRoles
        let audioDirs = audio.ordinalDirectories
        let matches = Set(candidates.compactMap { candidate -> String? in
            if let audioScopeID, candidate.scopeID != audioScopeID { return nil }
            guard let subtitle = comparisonPath(candidate.path, subtitle: true),
                  subtitle.ordinalDirectories == audioDirs,
                  subtitle.trackRoles == audioRoles,
                  let ordinal = trackOrdinal(in: subtitle.stem), ordinal == audioOrdinal else { return nil }
            return candidate.id
        })
        return matches.count == 1 ? matches.first : nil
    }

    private static let ordinalPatterns: [NSRegularExpression] = [
        try! NSRegularExpression(pattern: #"(?i)(?:track|trk|トラック|音声|ex)[\s._-]*0*(\d{1,4})(?:\b|[._\-–—\s【\[])"#),
        try! NSRegularExpression(pattern: #"(?:第|章节|章)\s*0*(\d{1,4})\s*(?:[话話回讲講章节章]|\b|[._\-–—\s【\[])"#),
        try! NSRegularExpression(pattern: #"^#\s*0*(\d{1,4})(?:\b|[._\-–—\s])"#),
        try! NSRegularExpression(pattern: #"^0*(\d{1,3})(?:[._\-–—\s\(\[\{【「（].*)?$"#)
    ]

    /// 提取文件名主干中的轨道序号；显式标记优先于前导编号。
    static func trackOrdinal(in name: String) -> Int? {
        let stem = normalized(name)
        for pattern in ordinalPatterns {
            let range = NSRange(stem.startIndex..<stem.endIndex, in: stem)
            if let match = pattern.firstMatch(in: stem, range: range) {
                for group in 1..<match.numberOfRanges {
                    if let capture = Range(match.range(at: group), in: stem), let value = Int(stem[capture]) {
                        return value
                    }
                }
            }
        }
        return nil
    }

    /// 仅当时长有效且同步字幕末行未显著短于音轨（误差 ≤ 35%）时放行；缺少任一时长的旧记录直接放行。
    static func passesDurationGate(ending: Double, duration: Double?) -> Bool {
        guard let duration, duration.isFinite, duration >= 90, ending.isFinite, ending >= 30 else { return true }
        return abs(ending - duration) / max(duration, ending) <= 0.35
    }

    static func resolve(context: SubtitleTrackContext, snapshot: SubtitleLibrarySnapshot,
                        lookup: SubtitleMatchLookupIndex? = nil) -> SubtitleMatchResolution {
        let index = lookup ?? SubtitleMatchLookupIndex(snapshot: snapshot)
        let matchedGroups = index.candidateGroups(for: context)
        let entries = index.entries(for: matchedGroups)
        let packageNames = index.packageNames
        let groupsByID = Dictionary(uniqueKeysWithValues: matchedGroups.map { ($0.id, $0) })
        let unconfirmedEntries = Set(entries.filter { entry in
            groupsByID[entry.groupID]?.scopePath.isEmpty == true
                && SubtitleGrouping.inheritsUnconfirmedPackageScope(packageNames[entry.packageID] ?? "")
        }.map(\.id))
        let pathCandidates = entries.map {
            SubtitlePathCandidate(id: $0.id, path: $0.relativeTrackPath.split(separator: "/").map(String.init))
        }
        var matchedEntries = context.scopeDisambiguator == nil
            ? matchingCandidateIDs(audioPath: context.relativePath, candidates: pathCandidates) : []
        if context.scopeDisambiguator == nil, context.relativePath.count == 1, matchedEntries.count > 1 {
            // 无目录上下文时：多目录命中同内容（相同 assetID）视为同一份字幕；不同内容才交由用户选择。
            let entriesByID = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
            let distinctAssets = Set(matchedEntries.compactMap { entriesByID[$0]?.assetID })
            if distinctAssets.count > 1 { matchedEntries.removeAll() }
        }
        var ordinalMatched = false
        if context.scopeDisambiguator == nil {
            if matchedEntries.count > 1 {
                // 路径回退产生的同目录歧义：轨道序号唯一一致者才升级为自动绑定。
                let narrowed = pathCandidates.filter { matchedEntries.contains($0.id) }
                if let ordinalCandidate = ordinalFallbackMatch(audioPath: context.relativePath, candidates: narrowed) {
                    matchedEntries = [ordinalCandidate]
                    ordinalMatched = true
                }
            } else if matchedEntries.isEmpty,
                      let ordinalCandidate = ordinalFallbackMatch(audioPath: context.relativePath, candidates: pathCandidates) {
                matchedEntries = [ordinalCandidate]
                ordinalMatched = true
            } else if matchedEntries.isEmpty {
                let fallback: (ids: Set<String>, ordinalMatched: Bool) = workScopeUniqueMatch(
                    audioPath: context.relativePath, candidates: pathCandidates)
                if !fallback.ids.isEmpty {
                    let entriesByID = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
                    let distinctAssets = Set(fallback.ids.compactMap { entriesByID[$0]?.assetID })
                    if distinctAssets.count == 1 {
                        matchedEntries = fallback.ids
                        ordinalMatched = fallback.ordinalMatched
                    }
                }
            }
        }
        // 外层压缩包仍带版本或来源后缀时保留人工确认，禁止随同内容或编号继承直接自动绑定。
        matchedEntries.subtract(unconfirmedEntries)
        // 时长守门：自动绑定的唯一候选若末行与音轨时长偏差过大，降级为手动确认，防错配。
        var durationRejected = false
        if !matchedEntries.isEmpty {
            let entriesByID = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
            matchedEntries = matchedEntries.filter { entryID in
                guard let entry = entriesByID[entryID], let asset = index.assetsByID[entry.assetID],
                      let ending = asset.endingSeconds else { return true }
                let passes = passesDurationGate(ending: ending, duration: context.duration)
                if !passes { durationRejected = true }
                return passes
            }
        }
        var byAsset: [String: SubtitleMatchCandidate] = [:]
        for entry in entries.sorted(by: { $0.originalPath < $1.originalPath }) {
            let packageName = packageNames[entry.packageID] ?? ""
            let unconfirmedOuterScope = unconfirmedEntries.contains(entry.id)
            let matched = matchedEntries.contains(entry.id)
            if let existing = byAsset[entry.assetID], existing.isAutomaticMatch || !matched { continue }
            byAsset[entry.assetID] = SubtitleMatchCandidate(
                assetID: entry.assetID, entryID: entry.id, fileName: entry.fileName,
                relativePath: entry.relativeTrackPath, packageName: packageName,
                reason: unconfirmedOuterScope ? "压缩包名还有版本或来源信息，请手动确认"
                    : matched ? (ordinalMatched ? "轨道序号一致" : "文件名和作品内路径一致，兼容音频格式差异")
                    : "目录、名称或版本范围需手动确认",
                isAutomaticMatch: matched
            )
        }
        let candidates = byAsset.values.sorted {
            if $0.isAutomaticMatch != $1.isAutomaticMatch { return $0.isAutomaticMatch }
            if $0.relativePath != $1.relativePath { return $0.relativePath < $1.relativePath }
            return $0.assetID < $1.assetID
        }
        let exact = candidates.filter(\.isAutomaticMatch)
        let diagnostic: String?
        if context.scopeDisambiguator != nil, !candidates.isEmpty {
            diagnostic = "服务端存在同名目录，请手动确认本地字幕，不根据目录次序自动绑定。"
        } else if exact.count > 1 {
            diagnostic = "多个不同内容的字幕都符合当前音轨，请手动选择。"
        } else if exact.isEmpty, !candidates.isEmpty {
            diagnostic = durationRejected
                ? "字幕时长与音轨差异较大，请手动确认。"
                : "已有本地字幕，但无法唯一确认名称、目录和版本，请手动选择。"
        } else {
            diagnostic = nil
        }
        return SubtitleMatchResolution(automaticCandidate: exact.count == 1 ? exact.first : nil,
                                       candidates: candidates, diagnostic: diagnostic)
    }

    /// 仅主站、本机导入与自建音源允许按 RJ 共享本地字幕候选，外源目录不跨站借用。
    static func supportsLocalLibraryCatalogue(_ catalogueID: String) -> Bool {
        catalogueID == "asmr.one" || catalogueID == "local" || catalogueID.hasPrefix("selfhosted_") || catalogueID == "selfhosted"
    }

    static func candidateGroups(for context: SubtitleTrackContext, in snapshot: SubtitleLibrarySnapshot) -> [SubtitleWorkGroup] {
        var result = snapshot.groups.filter {
            $0.resolvedWork?.catalogueID == context.catalogueID && $0.resolvedWork?.workID == context.workID
        }
        var seen = Set(result.map(\.id))
        guard supportsLocalLibraryCatalogue(context.catalogueID),
              let normalizedRJ = SubtitleRJ.normalized(context.sourceID) else { return result }
        let hasExternalCatalogueConflict = snapshot.verifiedWorks.contains {
            !supportsLocalLibraryCatalogue($0.catalogueID) && SubtitleRJ.normalized($0.sourceID) == normalizedRJ
        }
        guard !hasExternalCatalogueConflict else { return result }
        for group in snapshot.groups where !seen.contains(group.id) {
            if let resolved = group.resolvedWork {
                guard supportsLocalLibraryCatalogue(resolved.catalogueID),
                      SubtitleRJ.normalized(resolved.sourceID) == normalizedRJ else { continue }
            } else {
                guard group.recognitionIssue == nil,
                      group.detectedSourceID == normalizedRJ else { continue }
            }
            seen.insert(group.id)
            result.append(group)
        }
        return result
    }

    private struct ComparisonPath {
        let directories: [String]
        let stem: String
        let explicitFormat: String?

        var contentDirectories: [String] { directories.filter { !SubtitleMatching.isFormatDirectory($0) } }

        /// 剥离字幕容器、纯归档批次、中性音频外壳及无版本后缀的「RJ + 标题」目录，保留分碟、语言、音效与角色边界。
        var packagingDirectories: [String] {
            var result = contentDirectories.filter {
                !SubtitleMatching.isSubtitleWrapperDirectory($0)
                    && !SubtitleMatching.isNeutralAudioContainerDirectory($0)
            }
            while let first = result.first,
                  SubtitleMatching.isArchiveBundleWrapper(first) || SubtitleMatching.isWorkRJTitleWrapper(first) {
                result.removeFirst()
            }
            return result
        }

        var ordinalDirectories: [String] { packagingDirectories }

        var trackRoles: Set<TrackRole> {
            SubtitleMatching.detectTrackRoles(in: directories + [stem])
        }

        var discNumber: Int? {
            for component in directories {
                if component.hasPrefix("disc:"), let number = Int(component.dropFirst(5)) { return number }
            }
            return nil
        }

        var seMarkers: Set<String> {
            var markers: Set<String> = []
            for token in boundaryTokens {
                if SubtitleMatching.seWithTokens.contains(token) { markers.insert("se") }
                else if token == "secut" { markers.insert("secut") }
                else if SubtitleMatching.seWithoutTokens.contains(token) { markers.insert("nose") }
            }
            return markers
        }

        var languageMarkers: Set<String> {
            Set(boundaryTokens.compactMap { SubtitleMatching.languageGroups[$0] })
        }

        var hasVideoBoundary: Bool {
            directories.contains { dir in
                SubtitleMatching.videoBoundaryKeywords.contains { dir.contains($0) }
            }
        }

        var hasUnstrippedFormatModifier: Bool {
            directories.contains { component in
                guard !SubtitleMatching.isFormatDirectory(component) else { return false }
                let tokens = component.split { !$0.isLetter && !$0.isNumber }.map(String.init)
                return tokens.contains { SubtitleMatching.audioExtensions.contains($0) }
            }
        }

        private var boundaryTokens: [String] {
            (directories + [stem]).flatMap { $0.split { !$0.isLetter && !$0.isNumber }.map(String.init) }
        }
    }

    static func isInheritedWorkBoundaryDirectory(_ value: String) -> Bool {
        let lower = normalized(value)
        if isArchiveBundleWrapper(lower) { return false }
        let tokens = lower.split { !$0.isLetter && !$0.isNumber }.map(String.init)
        if tokens.contains(where: { workBoundaryTokens.contains($0) || seWithTokens.contains($0) || seWithoutTokens.contains($0) }) {
            return true
        }
        return !detectTrackRoles(in: [lower]).isEmpty
            || discExpression.firstMatch(in: lower, range: NSRange(lower.startIndex..<lower.endIndex, in: lower)) != nil
    }

    static func isSubtitleWrapperDirectoryName(_ value: String) -> Bool {
        subtitleWrapperDirectories.contains(normalized(value))
    }

    private static func isSubtitleWrapperDirectory(_ value: String) -> Bool {
        subtitleWrapperDirectories.contains(value)
    }

    private static func isNeutralAudioContainerDirectory(_ value: String) -> Bool {
        neutralAudioContainerDirectories.contains(value)
    }

    private static func isArchiveBundleWrapper(_ value: String) -> Bool {
        if archiveBundleKeywords.contains(where: { value.contains($0) }) { return true }
        let range = NSRange(value.startIndex..<value.endIndex, in: value)
        if bundleCountExpression.firstMatch(in: value, range: range) != nil { return true }
        return pureDateExpression.firstMatch(in: value, range: range) != nil
    }

    private static func isScopeCompatible(audio: ComparisonPath, subtitle: ComparisonPath, multiDiscWork: Bool) -> Bool {
        guard audio.trackRoles == subtitle.trackRoles else { return false }
        if let subFormat = subtitle.explicitFormat, subFormat != audio.explicitFormat { return false }
        if let aDisc = audio.discNumber, let sDisc = subtitle.discNumber {
            if aDisc != sDisc { return false }
        } else if multiDiscWork && (audio.discNumber != nil || subtitle.discNumber != nil) {
            return false
        }
        let aSE = audio.seMarkers, sSE = subtitle.seMarkers
        if !aSE.isEmpty && !sSE.isEmpty && aSE != sSE { return false }
        guard aSE.contains("secut") == sSE.contains("secut") else { return false }
        let aLang = audio.languageMarkers, sLang = subtitle.languageMarkers
        if !aLang.isEmpty && !sLang.isEmpty && aLang != sLang { return false }
        return true
    }

    private static func isWorkRJTitleWrapper(_ value: String) -> Bool {
        guard SubtitleRJ.extract(from: value).count == 1 else { return false }
        let tokens = value.split { !$0.isLetter && !$0.isNumber }.map(String.init)
        for token in tokens {
            if workBoundaryTokens.contains(token) { return false }
            if discExpression.firstMatch(in: token, range: NSRange(token.startIndex..<token.endIndex, in: token)) != nil {
                return false
            }
        }
        return detectTrackRoles(in: [value]).isEmpty
    }

    private static func detectTrackRoles(in components: [String]) -> Set<TrackRole> {
        var roles: Set<TrackRole> = []
        for raw in components {
            let lowered = raw.lowercased()
            if talkRoleKeywords.contains(where: { lowered.contains($0) }) { roles.insert(.talk) }
            if bonusRoleKeywords.contains(where: { lowered.contains($0) }) { roles.insert(.bonus) }
            if previewRoleKeywords.contains(where: { lowered.contains($0) }) { roles.insert(.preview) }
        }
        return roles
    }

    private static func isFormatDirectory(_ value: String) -> Bool {
        let range = NSRange(value.startIndex..<value.endIndex, in: value)
        return formatDirectoryExpression.firstMatch(in: value, range: range) != nil
    }

    private static func comparisonPath(_ path: [String], subtitle: Bool) -> ComparisonPath? {
        guard var name = path.last, !name.isEmpty else { return nil }
        name = normalized(name)
        if subtitle {
            let ext = (name as NSString).pathExtension
            guard subtitleExtensions.contains(ext) else { return nil }
            name = (name as NSString).deletingPathExtension
        }
        let ext = (name as NSString).pathExtension
        let format = audioExtensions.contains(ext) ? ext : nil
        if format != nil { name = (name as NSString).deletingPathExtension }
        name = normalized(name)
        guard !name.isEmpty else { return nil }
        var directories = Array(path.dropLast())
        while let first = directories.first, SubtitleRJ.isPureWrapper(first) { directories.removeFirst() }
        return ComparisonPath(directories: directories.map(directoryComparisonKey), stem: name, explicitFormat: format)
    }

    private static func normalized(_ text: String) -> String {
        text.precomposedStringWithCompatibilityMapping
            .folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
            .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    static func directoryComparisonKey(_ text: String) -> String {
        let value = normalized(text)
        let range = NSRange(value.startIndex..<value.endIndex, in: value)
        if let match = discExpression.firstMatch(in: value, range: range),
           let numberRange = Range(match.range(at: 1), in: value), let number = Int(value[numberRange]) {
            return "disc:\(number)"
        }
        return value
    }
}
