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
            let inheritedDirectories = ancestors.prefix(scopeIndex).filter {
                SubtitleRJ.extract(from: $0).isEmpty && SubtitleRJ.removingArchiveExtension($0) == $0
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

/// 远程和本地字幕共用此规则；相似度不能单独触发自动选择。
enum SubtitleMatching {
    static let ruleVersion = 4
    private static let subtitleExtensions = Set(["lrc", "srt", "vtt", "txt"])
    private static let audioExtensions = Set(["mp3", "wav", "flac", "m4a", "aac", "opus", "ogg", "aiff", "aif", "wma"])
    private static let discExpression = try! NSRegularExpression(pattern: #"^(?:cd|disc|disk)[\s_-]*([0-9]+)$"#)
    private static let formatDirectoryExpression: NSRegularExpression = {
        let formats = audioExtensions.sorted().joined(separator: "|")
        let ordinal = #"(?:[0-9]+[\s._:-]+|\[[0-9]+\][\s._:-]*)?"#
        let separators = #"[\s_.:()\[\]-]"#
        // 只有质量标签中的明确编码信息可以忽略。
        let quality = #"(?:[0-9]+(?:\.[0-9]+)?\s*(?:bits?|k?hz|kbps)|[0-9]+k(?:[0-9]+b)?|vbr)"#
        return try! NSRegularExpression(pattern: "^\(ordinal)(?:\(formats))(?:\(separators)+\(quality))*\(separators)*$")
    }()

    static func automaticMatch(audioPath: [String], candidates: [SubtitlePathCandidate], audioScopeID: String? = nil) -> String? {
        let matches = matchingCandidateIDs(audioPath: audioPath, candidates: candidates, audioScopeID: audioScopeID)
        if matches.count == 1 { return matches.first }
        guard matches.isEmpty else { return nil }
        return ordinalFallbackMatch(audioPath: audioPath, candidates: candidates, audioScopeID: audioScopeID)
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
        guard exact.isEmpty, audio.explicitFormat != nil else { return exact }
        // 只消去明确的格式包装；排序编号和音质可不同，内容、分碟与版本目录必须一致。
        let contentDirectories = audio.contentDirectories
        return Set(comparable.compactMap { candidate in
            candidate.path.contentDirectories == contentDirectories ? candidate.id : nil
        })
    }

    /// 轨道序号回退：路径匹配无果时，音轨与字幕的显式序号（track N / 第N话 / 前导编号）
    /// 唯一一致才返回候选；歧义一律交还手动，不自动绑定。
    private static func ordinalFallbackMatch(audioPath: [String], candidates: [SubtitlePathCandidate],
                                             audioScopeID: String? = nil) -> String? {
        guard let audio = comparisonPath(audioPath, subtitle: false),
              let audioOrdinal = trackOrdinal(in: audio.stem) else { return nil }
        let matches = Set(candidates.compactMap { candidate -> String? in
            if let audioScopeID, candidate.scopeID != audioScopeID { return nil }
            guard let subtitle = comparisonPath(candidate.path, subtitle: true),
                  subtitle.ordinalDirectories == audio.ordinalDirectories,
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

    /// 时长守门：同步字幕末行与音轨时长偏差超过 35% 视为可疑错配；
    /// 任一数据缺失或音轨过短时放行，维持既有行为。
    static func passesDurationGate(ending: Double, duration: Double?) -> Bool {
        guard let duration, duration.isFinite, duration >= 90, ending.isFinite, ending >= 30 else { return true }
        return abs(ending - duration) / max(duration, ending) <= 0.35
    }

    static func resolve(context: SubtitleTrackContext, snapshot: SubtitleLibrarySnapshot) -> SubtitleMatchResolution {
        let groups = Set(snapshot.groups.filter {
            $0.resolvedWork?.catalogueID == context.catalogueID && $0.resolvedWork?.workID == context.workID
        }.map(\.id))
        let entries = snapshot.entries.filter { groups.contains($0.groupID) }
        let packageNames = Dictionary(uniqueKeysWithValues: snapshot.packages.map { ($0.id, $0.fileName) })
        let groupsByID = Dictionary(uniqueKeysWithValues: snapshot.groups.map { ($0.id, $0) })
        let unconfirmedEntries = Set(entries.filter { entry in
            groupsByID[entry.groupID]?.scopePath.isEmpty == true
                && SubtitleGrouping.inheritsUnconfirmedPackageScope(packageNames[entry.packageID] ?? "")
        }.map(\.id))
        let pathCandidates = entries.filter { !unconfirmedEntries.contains($0.id) }.map {
            SubtitlePathCandidate(id: $0.id, path: $0.relativeTrackPath.split(separator: "/").map(String.init))
        }
        var matchedEntries = context.scopeDisambiguator == nil
            ? matchingCandidateIDs(audioPath: context.relativePath, candidates: pathCandidates) : []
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
            }
        }
        // 时长守门：自动绑定的唯一候选若末行与音轨时长严重不符，降级为手动确认，防错配。
        var durationRejected = false
        if !matchedEntries.isEmpty {
            let assetsByID = Dictionary(uniqueKeysWithValues: snapshot.assets.map { ($0.id, $0) })
            let entriesByID = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
            matchedEntries = matchedEntries.filter { entryID in
                guard let entry = entriesByID[entryID], let asset = assetsByID[entry.assetID],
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

    private struct ComparisonPath {
        let directories: [String]
        let stem: String
        let explicitFormat: String?

        var contentDirectories: [String] { directories.filter { !SubtitleMatching.isFormatDirectory($0) } }

        // 只消去明确的字幕包装，保留分碟、语言、音效与内容版本边界。
        var ordinalDirectories: [String] {
            contentDirectories.filter { !["字幕", "subtitles", "subtitle", "lyrics"].contains($0) }
        }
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
