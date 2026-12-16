import Foundation

/// 系列时间轴单个剧情节点，合并同一故事的双语译本与特典条目。
struct SeriesTimelineItem: Identifiable, Equatable, Sendable {
    let id: Int
    let primaryWork: Work
    let rjCode: String
    let volumeNumber: Int?
    let badgeText: String
    let isCurrent: Bool
    let releaseDateString: String
    let isBilingual: Bool
    let originalJapaneseWork: Work?
    let chineseWork: Work?
}

struct SeriesTimelineGroup: Equatable, Sendable {
    let seriesStem: String
    let items: [SeriesTimelineItem]
    let totalCount: Int
}

/// 本地系列标题规范化与分组逻辑。
enum SeriesTimelineExtractor {
    struct ParsedTitle: Sendable {
        let rawTitle: String
        let cleanedTitle: String
        let seriesAnchors: Set<String>
        let installmentKey: String
        let installmentLabel: String?
        let volumeNumber: Int?
        let hasEX: Bool
        let hasBonus: Bool
        let isChinese: Bool
        let isEarlyPurchaseBonus: Bool
        let cvName: String?
    }

    private struct VolumeMatch {
        let number: Int
        let removalRange: Range<String.Index>
    }

    struct MergedNode {
        let primaryWork: Work
        let parsed: ParsedTitle
        let isBilingual: Bool
        let hasEX: Bool
        let hasBonus: Bool
        let originalJapaneseWork: Work?
        let chineseWork: Work?
        let currentWorkIDs: Set<Int>
        let chronologicalRelease: String?
        let sortVolumeNumber: Int?
    }

    private struct NormalizedTitle {
        var text: String
        var hasEX = false
        var hasBonus = false
        var isChinese = false
        var isEarlyPurchaseBonus = false
        var cvName: String?
    }

    static func shouldLoadCircleCatalog(for title: String) -> Bool {
        let normalized = normalize(title).text
        let patterns = [
            #"(?i)\bvol(?:ume)?\.?\s*\d+\s*$"#,
            #"[!！]\s*\d{1,3}\s*(?:【[^】]*】)?\s*$"#,
            #"[!！]\s*$"#,
            #"[~～〜].+[~～〜]"#,
            #"『.+』"#,
            #"シリーズ|シリーズ作品|Series"#,
            #"第\s*\d+\s*(?:巻|部|弾|作|期|冊|[話话])"#
        ]
        return patterns.contains { pattern in
            normalized.range(of: pattern, options: .regularExpression) != nil
        }
    }

    static func extract(currentWork: Work, circleWorks: [Work]) -> SeriesTimelineGroup? {
        guard currentWork.id > 0 else { return nil }
        var uniqueWorks: [Int: Work] = [currentWork.id: currentWork]
        for work in circleWorks where work.id > 0 {
            uniqueWorks[work.id] = work
        }
        let parsedWorks = uniqueWorks.values.map { (work: $0, parsed: parseTitle($0.title)) }
        let current = parsedWorks.first { $0.work.id == currentWork.id }
        guard let current else { return nil }
        let relatedEditions = editionComponent(startingFrom: [current], in: parsedWorks)
            .filter { $0.work.id != currentWork.id }

        // 系列锚点基于同社团作品的结构化标题边界匹配。
        let anchorCandidates = current.parsed.seriesAnchors.union(relatedEditions.reduce(into: Set<String>()) {
            $0.formUnion($1.parsed.seriesAnchors)
        })
        let supportedAnchors = anchorCandidates.compactMap { anchor -> (String, [(work: Work, parsed: ParsedTitle)])? in
            let baseMembers = parsedWorks.filter { $0.parsed.seriesAnchors.contains(anchor) }
            // 按连通分量扩展明确关联的多语言版本，兼容三语链式关联。
            let members = editionComponent(startingFrom: baseMembers, in: parsedWorks)
            guard members.contains(where: { $0.work.id == currentWork.id }),
                  Set(members.map(\.parsed.installmentKey)).count >= 2,
                  members.contains(where: { hasInstallmentSignal($0.parsed) }) else { return nil }
            return (anchor, members)
        }
        guard let selected = supportedAnchors.sorted(by: {
            if $0.0.count != $1.0.count { return $0.0.count > $1.0.count }
            return $0.1.count > $1.1.count
        }).first else { return nil }

        let nodes = mergeEditions(selected.1)
        guard nodes.count >= 2 else { return nil }
        let sorted = sortNodes(nodes)
        let items = sorted.enumerated().map { index, node in
            let badge = makeBadgeText(index: index + 1, hasEX: node.hasEX,
                                      hasBonus: node.hasBonus, isBilingual: node.isBilingual)
            return SeriesTimelineItem(
                id: node.primaryWork.id,
                primaryWork: node.primaryWork,
                rjCode: realRJ(for: node.primaryWork),
                volumeNumber: node.sortVolumeNumber,
                badgeText: badge,
                isCurrent: node.currentWorkIDs.contains(currentWork.id),
                releaseDateString: formatDate(node.primaryWork.release),
                isBilingual: node.isBilingual,
                originalJapaneseWork: node.originalJapaneseWork,
                chineseWork: node.chineseWork
            )
        }
        return SeriesTimelineGroup(seriesStem: selected.0, items: items, totalCount: items.count)
    }

    private static func hasInstallmentSignal(_ parsed: ParsedTitle) -> Bool {
        parsed.volumeNumber != nil || parsed.installmentLabel != nil || parsed.hasBonus
    }

    // MARK: - 标题规范化

    static func parseTitle(_ raw: String) -> ParsedTitle {
        let normalized = normalize(raw)
        let title = normalized.text
        let volumeMatch = terminalVolume(in: title)
        let titleWithoutVolume: String
        if let range = volumeMatch?.removalRange {
            titleWithoutVolume = (String(title[..<range.lowerBound]) + String(title[range.upperBound...]))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            titleWithoutVolume = title
        }

        let chapter = trailingTildeChapter(in: titleWithoutVolume)
        let withoutChapter = chapter.map { String(titleWithoutVolume[..<$0.range.lowerBound]) }
            ?? titleWithoutVolume
        let append = trailingAppend(in: withoutChapter)
        let core = append.map { String(withoutChapter[..<$0.range.lowerBound]) } ?? withoutChapter
        let coreWithoutSeriesMarker = removingSeriesMarker(core)
        let canonicalCore = normalizeSeparators(coreWithoutSeriesMarker)
        let anchors = makeAnchorCandidates(core: canonicalCore)

        let chapterLabel = chapter?.label ?? append?.label ?? quotedInstallment(in: canonicalCore)
        let volume = volumeMatch?.number
        let installmentKey: String
        if let volume {
            installmentKey = "volume:\(volume)|chapter:\(canonicalKey(chapterLabel ?? ""))"
        } else if let chapterLabel, !chapterLabel.isEmpty {
            installmentKey = "chapter:\(canonicalKey(chapterLabel))"
        } else {
            installmentKey = "main"
        }

        return ParsedTitle(
            rawTitle: raw,
            cleanedTitle: normalizeSeparators(title),
            seriesAnchors: anchors,
            installmentKey: installmentKey,
            installmentLabel: chapterLabel,
            volumeNumber: volume,
            hasEX: normalized.hasEX,
            hasBonus: normalized.hasBonus,
            isChinese: normalized.isChinese || hasChineseEditionSuffix(raw),
            isEarlyPurchaseBonus: normalized.isEarlyPurchaseBonus,
            cvName: normalized.cvName
        )
    }

    private static func normalize(_ raw: String) -> NormalizedTitle {
        var result = NormalizedTitle(text: raw.precomposedStringWithCompatibilityMapping)
        result.text = result.text.replacingOccurrences(of: "　", with: " ")
            .replacingOccurrences(of: "《", with: "『")
            .replacingOccurrences(of: "》", with: "』")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // 剥离早期购入特典前缀。
        let earlyPattern = #"^\s*\d+日間限定早期購入特典[_＿\s]*"#
        if let regex = try? NSRegularExpression(pattern: earlyPattern, options: [.caseInsensitive]),
           let match = regex.firstMatch(in: result.text, range: NSRange(result.text.startIndex..., in: result.text)),
           let range = Range(match.range, in: result.text) {
            result.text.removeSubrange(range)
            result.isEarlyPurchaseBonus = true
            result.hasBonus = true
        }

        // 剥离首尾宣传、格式及演职员括号，保留未知括号。
        var didStrip = true
        while didStrip {
            didStrip = false
            if let prefix = edgeBracket(in: result.text, atStart: true), isRemovableWrapper(prefix.content) {
                applyWrapperMetadata(prefix.content, to: &result)
                result.text.removeSubrange(prefix.range)
                result.text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                didStrip = true
                continue
            }
            if let suffix = edgeBracket(in: result.text, atStart: false), isRemovableWrapper(suffix.content) {
                applyWrapperMetadata(suffix.content, to: &result)
                result.text.removeSubrange(suffix.range)
                result.text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                didStrip = true
            }
        }
        return result
    }

    private struct BracketSegment {
        let range: Range<String.Index>
        let content: String
    }

    private static func edgeBracket(in text: String, atStart: Bool) -> BracketSegment? {
        guard !text.isEmpty else { return nil }
        let pairs: [(Character, Character)] = [("【", "】"), ("[", "]"), ("（", "）"), ("(", ")")]
        if atStart {
            guard let pair = pairs.first(where: { text.first == $0.0 }),
                  let close = text.firstIndex(of: pair.1) else { return nil }
            let end = text.index(after: close)
            let range = text.startIndex..<end
            return BracketSegment(range: range, content: String(text[text.index(after: text.startIndex)..<close]))
        }
        guard let pair = pairs.first(where: { text.last == $0.1 }),
              let open = text.lastIndex(of: pair.0),
              text.endIndex > text.index(after: open) else { return nil }
        let range = open..<text.endIndex
        let close = text.index(before: text.endIndex)
        return BracketSegment(range: range, content: String(text[text.index(after: open)..<close]))
    }

    private static func isRemovableWrapper(_ content: String) -> Bool {
        let lower = content.lowercased()
        let knownTokens = ["cv", "配音", "ku100", "バイノーラル", "binaural", "asmr", "dl版", "dlsite",
                           "日文版", "日版", "简体中文", "簡体中文", "繁體中文", "繁体中文", "简中", "簡中", "繁中",
                           "简体", "簡体", "繁体", "繁體", "中文版", "汉化", "漢化", "翻訳", "翻译",
                           "特典", "購入特典", "購入", "早期", "限定", "割引", "まで", "sale", "bonus", "exトラック"]
        return knownTokens.contains(where: { lower.contains($0.lowercased()) })
    }

    private static func applyWrapperMetadata(_ content: String, to title: inout NormalizedTitle) {
        let lower = content.lowercased()
        if lower.contains("cv") {
            title.cvName = content.replacingOccurrences(of: #"(?i)^\s*CV\s*[.:：]?\s*"#,
                                                        with: "", options: .regularExpression)
        }
        if lower.contains("ku100") || lower.contains("バイノーラル") || lower.contains("binaural") || lower.contains("asmr") {
            // 音频与录音格式标记，不参与主干匹配。
        }
        if lower.contains("中文") || lower.contains("简中") || lower.contains("簡中") || lower.contains("繁中")
            || lower.contains("简体") || lower.contains("簡体") || lower.contains("繁体") || lower.contains("繁體")
            || lower.contains("漢化") || lower.contains("汉化") || lower.contains("翻訳") || lower.contains("翻译") {
            title.isChinese = true
        }
        if lower.contains("特典") || lower.contains("bonus") || lower.contains("exトラック") {
            title.hasBonus = true
        }
        if lower.contains("exトラック") || lower.contains("ex track") || lower.range(of: #"(^|[^a-z])ex([^a-z]|$)"#, options: .regularExpression) != nil {
            title.hasEX = true
        }
    }

    private static func hasChineseEditionSuffix(_ title: String) -> Bool {
        let lower = title.lowercased()
        return lower.contains("_zh") || lower.contains("_cn")
            || lower.contains("_tw") || lower.contains("_hk")
            || lower.contains("_hans") || lower.contains("_hant")
    }

    private static func terminalVolume(in title: String) -> VolumeMatch? {
        let patterns: [(pattern: String, removeWholeMatch: Bool)] = [
            (#"(?i)(?:\bvol(?:ume)?\.?\s*|第\s*)([0-9]{1,3})(?:\s*(?:巻|部|弾|作|期|冊|話|话))?\s*$"#, true),
            (#"[!！]\s*([0-9]{1,3})\s*$"#, false),
            (#"\s+([0-9]{1,3})\s*$"#, true)
        ]
        for candidate in patterns {
            guard let regex = try? NSRegularExpression(pattern: candidate.pattern),
                  let match = regex.firstMatch(in: title, range: NSRange(title.startIndex..., in: title)),
                  let numberRange = Range(match.range(at: 1), in: title),
                  let number = Int(title[numberRange]) else { continue }
            let removeRange = candidate.removeWholeMatch
                ? Range(match.range, in: title)
                : numberRange
            guard let removeRange else { continue }
            return VolumeMatch(number: number, removalRange: removeRange)
        }
        return nil
    }

    private static func trailingAppend(in title: String) -> (label: String, range: Range<String.Index>)? {
        let pattern = #"(?i)(?:\s|[-~～])+(Append|After|Extra|番外(?:編)?)\s*$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: title, range: NSRange(title.startIndex..., in: title)),
              let labelRange = Range(match.range(at: 1), in: title),
              let wholeRange = Range(match.range, in: title) else { return nil }
        return (String(title[labelRange]), wholeRange)
    }

    private static func trailingTildeChapter(in title: String) -> (label: String, range: Range<String.Index>)? {
        guard let regex = try? NSRegularExpression(pattern: #"[~～〜]\s*([^~～〜]+?)\s*[~～〜]\s*$"#),
              let match = regex.firstMatch(in: title, range: NSRange(title.startIndex..., in: title)),
              let labelRange = Range(match.range(at: 1), in: title),
              let fullRange = Range(match.range, in: title) else { return nil }
        let label = String(title[labelRange]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty else { return nil }
        return (label, fullRange)
    }

    private static func quotedInstallment(in title: String) -> String? {
        guard let open = title.firstIndex(of: "『"), let close = title[open...].firstIndex(of: "』") else { return nil }
        return String(title[open...close])
    }

    private static func removingSeriesMarker(_ text: String) -> String {
        text.replacingOccurrences(of: #"(?i)\s*(?:シリーズ|系列)\s*$"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func normalizeSeparators(_ text: String) -> String {
        text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "!！-—_:#：")))
    }

    private static let traditionalToSimplifiedTransform = StringTransform(rawValue: "Traditional-Simplified")

    private static func isSufficientAnchor(_ value: String) -> Bool {
        if value.count >= 6 { return true }
        guard value.count >= 3 else { return false }
        return value.unicodeScalars.contains { scalar in
            (0x4E00...0x9FFF).contains(scalar.value) || (0x3400...0x4DBF).contains(scalar.value)
        }
    }

    private static func makeAnchorCandidates(core: String) -> Set<String> {
        var anchors = Set<String>()
        let value = normalizeSeparators(core)
        if isSufficientAnchor(value) {
            anchors.insert(value)
            if let simplified = value.applyingTransform(traditionalToSimplifiedTransform, reverse: false) {
                anchors.insert(normalizeSeparators(simplified))
            }
        }

        if let quote = value.firstIndex(of: "『") {
            let beforeQuote = normalizeSeparators(String(value[..<quote]))
            if isSufficientAnchor(beforeQuote) {
                anchors.insert(beforeQuote)
                if let simplified = beforeQuote.applyingTransform(traditionalToSimplifiedTransform, reverse: false) {
                    anchors.insert(normalizeSeparators(simplified))
                }
            }
            if let close = value[quote...].firstIndex(of: "』") {
                let throughQuote = normalizeSeparators(String(value[...close]))
                if isSufficientAnchor(throughQuote) {
                    anchors.insert(throughQuote)
                    if let simplified = throughQuote.applyingTransform(traditionalToSimplifiedTransform, reverse: false) {
                        anchors.insert(normalizeSeparators(simplified))
                    }
                }
            }
        }

        // 提取标点后的数字卷号。
        if let delimiter = value.firstIndex(where: { $0 == "!" || $0 == "！" }), delimiter < value.endIndex {
            let root = normalizeSeparators(String(value[...delimiter]))
            if isSufficientAnchor(root) {
                anchors.insert(root)
                if let simplified = root.applyingTransform(traditionalToSimplifiedTransform, reverse: false) {
                    anchors.insert(normalizeSeparators(simplified))
                }
            }
        }
        return anchors
    }

    private static func canonicalKey(_ value: String) -> String {
        value.precomposedStringWithCompatibilityMapping.lowercased()
            .replacingOccurrences(of: #"[\s　]+"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "～", with: "~")
    }

    // MARK: - 版本与特典合并

    /// 基于 `areConfirmedEditions` 做广度优先遍历，返回从起始集合可达的完整译本连通分量。
    private static func editionComponent(
        startingFrom seeds: [(work: Work, parsed: ParsedTitle)],
        in pool: [(work: Work, parsed: ParsedTitle)]
    ) -> [(work: Work, parsed: ParsedTitle)] {
        var component: [(work: Work, parsed: ParsedTitle)] = []
        var visited = Set<Int>()
        for seed in seeds where visited.insert(seed.work.id).inserted {
            component.append(seed)
        }
        var queueIndex = 0
        while queueIndex < component.count {
            let current = component[queueIndex]
            queueIndex += 1
            for candidate in pool where !visited.contains(candidate.work.id) {
                if areConfirmedEditions(current, candidate) {
                    visited.insert(candidate.work.id)
                    component.append(candidate)
                }
            }
        }
        return component
    }

    private static func mergeEditions(_ members: [(work: Work, parsed: ParsedTitle)]) -> [MergedNode] {
        var unused = members.sorted { lhs, rhs in
            if lhs.parsed.isEarlyPurchaseBonus != rhs.parsed.isEarlyPurchaseBonus {
                return !lhs.parsed.isEarlyPurchaseBonus
            }
            return lhs.work.id < rhs.work.id
        }
        var nodes: [MergedNode] = []
        while !unused.isEmpty {
            let base = unused.removeFirst()
            var editions = [base]
            var queueIndex = 0
            while queueIndex < editions.count {
                let current = editions[queueIndex]
                queueIndex += 1
                var remaining: [(work: Work, parsed: ParsedTitle)] = []
                remaining.reserveCapacity(unused.count)
                for candidate in unused {
                    if areConfirmedEditions(current, candidate) {
                        editions.append(candidate)
                    } else {
                        remaining.append(candidate)
                    }
                }
                unused = remaining
            }

            // 仅当故事主标题一致且有明确身份关联时折叠特典。
            let bonusIndices = unused.indices.filter { idx in
                let candidate = unused[idx]
                return editions.contains { entry in
                    entry.parsed.isEarlyPurchaseBonus != candidate.parsed.isEarlyPurchaseBonus
                        && entry.parsed.installmentKey == candidate.parsed.installmentKey
                        && canonicalKey(entry.parsed.cleanedTitle) == canonicalKey(candidate.parsed.cleanedTitle)
                        && hasSameProductIdentity(entry.work, candidate.work)
                }
            }
            let bonuses = bonusIndices.map { unused[$0] }
            for index in bonusIndices.reversed() { unused.remove(at: index) }
            let allEntries = editions + bonuses
            let zh = confirmedChineseEdition(in: editions)
                ?? editions.first(where: isChineseEdition)
            let ja = confirmedOriginalJapaneseEdition(in: editions, excludingID: zh?.work.id)
                ?? editions.first(where: {
                    $0.work.id != zh?.work.id && !isChineseEdition($0) && !isNonChineseForeignEdition($0)
                })
            let bilingual = zh != nil && ja != nil
            let primary = zh?.work ?? base.work
            let primaryParsed = zh?.parsed ?? base.parsed
            let ordinaryEntry = allEntries.first(where: { !$0.parsed.isEarlyPurchaseBonus }) ?? base
            let resolvedPrimary = zh != nil ? primary : ordinaryEntry.work
            let resolvedParsed = zh != nil ? primaryParsed : ordinaryEntry.parsed
            let currentIDs = Set(allEntries.map(\.work.id))
            let earliestEditionRelease = editions
                .compactMap { normalizedRelease($0.work.release) }
                .min()
            let chronologicalRelease = earliestEditionRelease ?? normalizedRelease(resolvedPrimary.release)
            let sortVolumeNumber = resolvedParsed.volumeNumber ?? allEntries.compactMap(\.parsed.volumeNumber).min()
            nodes.append(MergedNode(
                primaryWork: resolvedPrimary,
                parsed: resolvedParsed,
                isBilingual: bilingual,
                hasEX: allEntries.contains(where: { $0.parsed.hasEX }),
                hasBonus: allEntries.contains(where: { $0.parsed.hasBonus }),
                originalJapaneseWork: bilingual ? ja?.work : nil,
                chineseWork: bilingual ? zh?.work : nil,
                currentWorkIDs: currentIDs,
                chronologicalRelease: chronologicalRelease,
                sortVolumeNumber: sortVolumeNumber
            ))
        }
        return nodes
    }

    private static func isChineseEdition(_ entry: (work: Work, parsed: ParsedTitle)) -> Bool {
        if entry.parsed.isChinese { return true }
        let lang = entry.work.resolvedLanguageCode.lowercased()
        if lang.contains("chi") || lang.contains("zh") || lang.contains("hans") || lang.contains("hant")
            || lang.contains("中文") || lang.contains("简中") || lang.contains("繁中") {
            return true
        }
        guard let id = entry.work.sourceId?.lowercased() else { return false }
        return id.hasSuffix("_zh") || id.hasSuffix("_cn")
            || id.hasSuffix("_tw") || id.hasSuffix("_hk")
            || id.hasSuffix("_hans") || id.hasSuffix("_hant")
    }

    private static func isNonChineseForeignEdition(_ entry: (work: Work, parsed: ParsedTitle)) -> Bool {
        let lang = entry.work.resolvedLanguageCode.lowercased()
        if lang.contains("eng") || lang.contains("ko") || lang.contains("kr") {
            return true
        }
        if let id = entry.work.sourceId?.lowercased(),
           id.hasSuffix("_en") || id.hasSuffix("_eng") || id.hasSuffix("_kr") || id.hasSuffix("_ko") {
            return true
        }
        let lowerTitle = entry.work.title.lowercased()
        return lowerTitle.contains("english") || lowerTitle.contains("korean")
    }

    private static func confirmedChineseEdition(
        in editions: [(work: Work, parsed: ParsedTitle)]
    ) -> (work: Work, parsed: ParsedTitle)? {
        let simplifiedTags: Set<String> = ["zh", "zh-cn", "zh_cn", "zh-hans", "zh_hans", "chi_hans", "chi-hans", "cn", "简中", "简体中文"]
        let traditionalTags: Set<String> = ["zh-tw", "zh_tw", "zh-hk", "zh_hk", "zh-hant", "zh_hant", "chi_hant", "chi-hant", "chi", "tw", "hk", "繁中", "繁體中文", "繁体中文"]
        var fallbackTraditional: (work: Work, parsed: ParsedTitle)?
        for source in editions {
            let sourceLang = source.work.resolvedLanguageCode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !sourceLang.isEmpty {
                if simplifiedTags.contains(sourceLang) { return source }
                if fallbackTraditional == nil, traditionalTags.contains(sourceLang) {
                    fallbackTraditional = source
                }
            }
            guard let links = source.work.otherLanguageEditions else { continue }
            for link in links {
                let lower = link.lang.lowercased()
                if simplifiedTags.contains(lower),
                   let target = editions.first(where: { $0.work.id == link.id }) {
                    return target
                }
                if fallbackTraditional == nil, traditionalTags.contains(lower),
                   let target = editions.first(where: { $0.work.id == link.id }) {
                    fallbackTraditional = target
                }
            }
        }
        return fallbackTraditional
    }

    private static func confirmedOriginalJapaneseEdition(
        in editions: [(work: Work, parsed: ParsedTitle)],
        excludingID: Int?
    ) -> (work: Work, parsed: ParsedTitle)? {
        for source in editions {
            guard let links = source.work.otherLanguageEditions else { continue }
            for link in links where link.id != excludingID {
                let lower = link.lang.lowercased()
                let isJa = lower == "ja" || lower == "jp" || lower == "jpn"
                    || lower.hasPrefix("ja-") || lower.hasPrefix("ja_")
                if (link.isOriginal || isJa),
                   let target = editions.first(where: { $0.work.id == link.id }) {
                    return target
                }
            }
        }
        return nil
    }

    private static func normalizedRelease(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private static func areConfirmedEditions(
        _ lhs: (work: Work, parsed: ParsedTitle),
        _ rhs: (work: Work, parsed: ParsedTitle)
    ) -> Bool {
        if lhs.work.otherLanguageEditions?.contains(where: { $0.id == rhs.work.id }) == true
            || rhs.work.otherLanguageEditions?.contains(where: { $0.id == lhs.work.id }) == true {
            return true
        }
        if let leftOrigin = lhs.work.resolvedOriginalWorkno,
           let rightOrigin = rhs.work.resolvedOriginalWorkno,
           leftOrigin == rightOrigin {
            return true
        }
        guard !isNonChineseForeignEdition(lhs), !isNonChineseForeignEdition(rhs),
              let left = lhs.work.sourceId, let right = rhs.work.sourceId,
              left.caseInsensitiveCompare(right) != .orderedSame else {
            return false
        }
        return sourceRoot(left) == sourceRoot(right)
            && (hasChineseEditionSuffix(left) || hasChineseEditionSuffix(right))
    }

    private static func sourceRoot(_ sourceID: String) -> String {
        sourceID.replacingOccurrences(of: #"(?i)_(zh|cn|tw|hk|hans|hant|sc|tc)$"#, with: "", options: .regularExpression)
    }

    private static func hasSameProductIdentity(_ lhs: Work, _ rhs: Work) -> Bool {
        if let left = lhs.sourceId, let right = rhs.sourceId, !left.isEmpty, left == right {
            return true
        }
        if lhs.otherLanguageEditions?.contains(where: { $0.id == rhs.id }) == true
            || rhs.otherLanguageEditions?.contains(where: { $0.id == lhs.id }) == true {
            return true
        }
        return false
    }

    // MARK: - 排序与展示

    private struct NodeSortKey: Comparable {
        let missingRelease: Int
        let release: String
        let missingVolume: Int
        let volume: Int
        let id: Int

        static func < (lhs: NodeSortKey, rhs: NodeSortKey) -> Bool {
            if lhs.missingRelease != rhs.missingRelease { return lhs.missingRelease < rhs.missingRelease }
            if lhs.release != rhs.release { return lhs.release < rhs.release }
            if lhs.missingVolume != rhs.missingVolume { return lhs.missingVolume < rhs.missingVolume }
            if lhs.volume != rhs.volume { return lhs.volume < rhs.volume }
            return lhs.id < rhs.id
        }
    }

    private static func sortKey(for node: MergedNode) -> NodeSortKey {
        let release = node.chronologicalRelease
        let volume = node.sortVolumeNumber
        return NodeSortKey(
            missingRelease: release == nil ? 1 : 0,
            release: release ?? "",
            missingVolume: volume == nil ? 1 : 0,
            volume: volume ?? Int.max,
            id: node.primaryWork.id
        )
    }

    /// 严格弱序比较器：按原版发售日、卷号（缺失值置后）、作品 ID 做字典序全序比较。
    static func compareNodes(_ lhs: MergedNode, _ rhs: MergedNode) -> Bool {
        sortKey(for: lhs) < sortKey(for: rhs)
    }

    static func sortNodes(_ nodes: [MergedNode]) -> [MergedNode] {
        nodes.sorted(by: compareNodes)
    }

    private static func makeBadgeText(index: Int, hasEX: Bool, hasBonus: Bool, isBilingual: Bool) -> String {
        var badge = String(format: NeiroLocalization.string("第 %d 作"), index)
        if hasEX { badge += " · +EX" }
        else if hasBonus { badge += " · +特典" }
        if isBilingual { badge += " · " + NeiroLocalization.string("双语") }
        return badge
    }

    private static func realRJ(for work: Work) -> String {
        guard let source = work.sourceId, !source.isEmpty else { return work.displayId }
        return sourceRoot(source)
    }

    private static func formatDate(_ release: String?) -> String {
        guard let release, release.count >= 7 else { return "" }
        let parts = release.split(separator: "-")
        if parts.count >= 2 { return "\(parts[0]).\(parts[1])" }
        return String(release.prefix(7)).replacingOccurrences(of: "-", with: ".")
    }
}
