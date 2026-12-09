import Foundation

struct JasmrParsedItem: Sendable {
    let id: Int
    let rawWorkKey: String
    let catalogRJ: String?
    let pageURL: URL
    let siteCoverURL: URL?
    let mediaURL: URL?
    let mediaFormatHint: String?
    let durationSeconds: Int?
    let ageRating: String?
    let earlyAccessLocked: Bool
    let status: String?
    let localizedVariants: [ExternalSourceContentLanguage: ExternalLocalizedVariant]

    var defaultVariant: ExternalLocalizedVariant {
        localizedVariants[.chinese]
            ?? localizedVariants[.japanese]
            ?? localizedVariants[.english]
            ?? ExternalLocalizedVariant(
                language: .japanese,
                title: catalogRJ ?? rawWorkKey,
                genres: [],
                audioChapters: [],
                circleName: nil,
                voiceActors: []
            )
    }
}

struct JasmrParsedSearchPage: Sendable {
    let items: [JasmrParsedItem]
    let totalCount: Int
}

/// 纯解析 `jasmr.net` REST JSON（搜索列表与单作详情），不做网络请求。
enum JasmrPageParser {
    static let baseURL = URL(string: "https://www.jasmr.net")!

    static func parseSearchPage(data: Data) throws -> JasmrParsedSearchPage {
        let rootObject = try JSONSerialization.jsonObject(with: data)
        guard let root = rootObject as? [String: Any],
              let rawResults = root["results"] as? [Any] else {
            throw ExternalSourceError.malformedResponse(endpoint: "jasmr search", field: "results")
        }
        let totalCount = intValue(root["totalCount"]) ?? rawResults.count
        var items: [JasmrParsedItem] = []
        items.reserveCapacity(rawResults.count)
        for element in rawResults {
            guard let dict = element as? [String: Any],
                  let parsed = parseItemDictionary(dict) else {
                continue
            }
            if !parsed.earlyAccessLocked && (parsed.status == nil || parsed.status == "approved") {
                items.append(parsed)
            }
        }
        return JasmrParsedSearchPage(items: items, totalCount: max(0, totalCount))
    }

    static func parseDetail(data: Data) throws -> JasmrParsedItem {
        let rootObject = try JSONSerialization.jsonObject(with: data)
        guard let dict = rootObject as? [String: Any],
              let parsed = parseItemDictionary(dict) else {
            throw ExternalSourceError.malformedResponse(endpoint: "jasmr videos", field: "item")
        }
        return parsed
    }

    private static func parseItemDictionary(_ dict: [String: Any]) -> JasmrParsedItem? {
        guard let id = intValue(dict["id"]), id > 0 else { return nil }
        let catalogRJ = stringValue(dict["rjCode"]).flatMap { ExternalRJPattern.normalized($0) }
        let rawWorkKey = catalogRJ ?? "id:\(id)"
        let pageURL = watchPageURL(catalogRJ: catalogRJ, id: id)

        let rawImage = stringValue(dict["thumbnail"]) ?? stringValue(dict["image"])
        let siteCoverURL = rawImage.flatMap { resolveSiteURL($0) }

        let rawSource = stringValue(dict["source"])
        let mediaURL = rawSource.flatMap { resolveSiteURL($0) }
        let mediaFormatHint = mediaURL.flatMap { ext -> String? in
            let lowered = ext.pathExtension.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return lowered.isEmpty ? nil : lowered
        }

        let earlyAccessLocked = boolValue(dict["earlyAccessLocked"]) ?? false
        let status = stringValue(dict["status"])?.lowercased()
        let ageRating = normalizeAgeRating(stringValue(dict["ageRating"]))
        let durationSeconds = parseDurationSeconds(dict["duration"])

        let titleMap = parseLanguageMap(dict["title"])
        let circleInfo = parseCircle(dict["circle"])
        let (genresByLang, vasByLang) = parseTagsAndVAs(dict["tags"])
        let chaptersByLang = parseChapters(dict["tracks"], rawWorkKey: rawWorkKey)

        var variants: [ExternalSourceContentLanguage: ExternalLocalizedVariant] = [:]
        for lang in ExternalSourceContentLanguage.allCases {
            let resolvedTitle = pickTitle(for: lang, in: titleMap, fallback: catalogRJ ?? rawWorkKey)
            let variant = ExternalLocalizedVariant(
                language: lang,
                title: resolvedTitle,
                genres: genresByLang[lang] ?? [],
                audioChapters: chaptersByLang[lang] ?? [],
                circleName: circleInfo,
                voiceActors: vasByLang[lang] ?? []
            )
            variants[lang] = variant
        }

        return JasmrParsedItem(
            id: id,
            rawWorkKey: rawWorkKey,
            catalogRJ: catalogRJ,
            pageURL: pageURL,
            siteCoverURL: siteCoverURL,
            mediaURL: mediaURL,
            mediaFormatHint: mediaFormatHint,
            durationSeconds: durationSeconds,
            ageRating: ageRating,
            earlyAccessLocked: earlyAccessLocked,
            status: status,
            localizedVariants: variants
        )
    }

    private static func watchPageURL(catalogRJ: String?, id: Int) -> URL {
        if let catalogRJ {
            return baseURL.appendingPathComponent("zh/watch/\(catalogRJ)")
        }
        return baseURL.appendingPathComponent("zh/watch/\(id)")
    }

    private static func resolveSiteURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("/") {
            guard !trimmed.hasPrefix("//") else { return nil }
            return URL(string: trimmed, relativeTo: baseURL)?.absoluteURL
        }
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "https",
              url.host != nil,
              url.user == nil,
              url.password == nil else {
            return nil
        }
        return url
    }

    private static func parseLanguageMap(_ raw: Any?) -> [ExternalSourceContentLanguage: String] {
        let obj = unwrapJSONObject(raw)
        if let dict = obj as? [String: Any] {
            var map: [ExternalSourceContentLanguage: String] = [:]
            if let cn = stringValue(dict["chinese"]) { map[.chinese] = cn }
            if let jp = stringValue(dict["japanese"]) { map[.japanese] = jp }
            if let en = stringValue(dict["english"]) { map[.english] = en }
            return map
        }
        if let single = stringValue(raw) {
            return [.japanese: single, .chinese: single, .english: single]
        }
        return [:]
    }

    private static func pickTitle(for language: ExternalSourceContentLanguage,
                                  in map: [ExternalSourceContentLanguage: String],
                                  fallback: String) -> String {
        let order: [ExternalSourceContentLanguage]
        switch language {
        case .chinese: order = [.chinese, .japanese, .english]
        case .japanese: order = [.japanese, .chinese, .english]
        case .english: order = [.english, .japanese, .chinese]
        }
        for candidate in order {
            if let value = map[candidate], !value.isEmpty {
                return value
            }
        }
        return fallback
    }

    private static func parseCircle(_ raw: Any?) -> String? {
        guard let dict = unwrapJSONObject(raw) as? [String: Any] else {
            return stringValue(raw)
        }
        return stringValue(dict["kana"]) ?? stringValue(dict["name"]) ?? stringValue(dict["romaji"])
    }

    private static func parseTagsAndVAs(_ raw: Any?) -> (
        genres: [ExternalSourceContentLanguage: [String]],
        vas: [ExternalSourceContentLanguage: [String]]
    ) {
        guard let array = unwrapJSONObject(raw) as? [[String: Any]] else {
            return ([:], [:])
        }
        var genres: [ExternalSourceContentLanguage: [String]] = [.chinese: [], .japanese: [], .english: []]
        var vas: [ExternalSourceContentLanguage: [String]] = [.chinese: [], .japanese: [], .english: []]
        for entry in array {
            let entryType = stringValue(entry["type"])?.lowercased() ?? "tag"
            let cn = stringValue(entry["chinese"])
            let jp = stringValue(entry["japanese"])
            let en = stringValue(entry["english"])
            for lang in ExternalSourceContentLanguage.allCases {
                let value: String?
                switch lang {
                case .chinese: value = cn ?? jp ?? en
                case .japanese: value = jp ?? cn ?? en
                case .english: value = en ?? jp ?? cn
                }
                guard let value, !value.isEmpty else { continue }
                if entryType == "va" {
                    if !(vas[lang] ?? []).contains(value) {
                        vas[lang, default: []].append(value)
                    }
                } else {
                    if !(genres[lang] ?? []).contains(value) {
                        genres[lang, default: []].append(value)
                    }
                }
            }
        }
        return (genres, vas)
    }

    private static func parseChapters(_ raw: Any?,
                                      rawWorkKey: String) -> [ExternalSourceContentLanguage: [ExternalAudioChapter]] {
        guard let array = unwrapJSONObject(raw) as? [[String: Any]], !array.isEmpty else {
            return [:]
        }
        let trackKey = "jasmr:\(rawWorkKey)/audio:main"
        var result: [ExternalSourceContentLanguage: [ExternalAudioChapter]] = [
            .chinese: [], .japanese: [], .english: []
        ]
        var cursor: Double = 0
        for (index, item) in array.enumerated() {
            let titleMap = parseLanguageMap(item["title"])
            let fallback = String(format: "%02d", index + 1)
            for lang in ExternalSourceContentLanguage.allCases {
                let title = pickTitle(for: lang, in: titleMap, fallback: fallback)
                result[lang, default: []].append(
                    ExternalAudioChapter(title: title, startTime: cursor, rawTrackKey: trackKey)
                )
            }
            if let length = doubleValue(item["length"]), length.isFinite, length > 0 {
                cursor += length
            }
        }
        return result
    }

    private static func unwrapJSONObject(_ raw: Any?) -> Any? {
        guard let raw else { return nil }
        if let str = raw as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            guard (trimmed.hasPrefix("{") || trimmed.hasPrefix("[")),
                  let data = trimmed.data(using: .utf8),
                  let parsed = try? JSONSerialization.jsonObject(with: data) else {
                return nil
            }
            return parsed
        }
        return raw
    }

    private static func parseDurationSeconds(_ raw: Any?) -> Int? {
        if let number = doubleValue(raw), number.isFinite, number > 0,
           number <= APINumericBounds.maximumSeconds {
            return Int(number.rounded(.towardZero))
        }
        guard let text = stringValue(raw) else { return nil }
        let rawParts = text.split(separator: ":")
        let parts = rawParts.compactMap { Int($0) }
        guard !parts.isEmpty, parts.count == rawParts.count, parts.allSatisfy({ $0 >= 0 }) else { return nil }
        switch parts.count {
        case 1: return parts[0] > 0 ? parts[0] : nil
        case 2:
            let (m, o1) = parts[0].multipliedReportingOverflow(by: 60)
            let (total, o2) = m.addingReportingOverflow(parts[1])
            return (!o1 && !o2 && total > 0 && Double(total) <= APINumericBounds.maximumSeconds) ? total : nil
        case 3:
            let (h, o1) = parts[0].multipliedReportingOverflow(by: 3_600)
            let (m, o2) = parts[1].multipliedReportingOverflow(by: 60)
            let (hm, o3) = h.addingReportingOverflow(m)
            let (total, o4) = hm.addingReportingOverflow(parts[2])
            return (!o1 && !o2 && !o3 && !o4 && total > 0 && Double(total) <= APINumericBounds.maximumSeconds) ? total : nil
        default: return nil
        }
    }

    private static func normalizeAgeRating(_ raw: String?) -> String? {
        guard let lower = raw?.lowercased() else { return nil }
        if lower.contains("r18") || lower == "adult" { return "adult" }
        if lower.contains("r15") || lower == "r-15" { return "r15" }
        if lower.contains("all") || lower == "general" || lower == "sfw" { return "general" }
        return nil
    }

    private static func stringValue(_ raw: Any?) -> String? {
        guard let text = raw as? String else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func intValue(_ raw: Any?) -> Int? {
        if let n = raw as? Int { return n }
        if let n = raw as? NSNumber { return n.intValue }
        if let s = raw as? String { return Int(s.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return nil
    }

    private static func doubleValue(_ raw: Any?) -> Double? {
        if let n = raw as? Double { return n }
        if let n = raw as? Int { return Double(n) }
        if let n = raw as? NSNumber { return n.doubleValue }
        if let s = raw as? String { return Double(s.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return nil
    }

    private static func boolValue(_ raw: Any?) -> Bool? {
        if let b = raw as? Bool { return b }
        if let n = raw as? NSNumber { return n.boolValue }
        if let s = (raw as? String)?.lowercased() {
            if s == "true" || s == "1" { return true }
            if s == "false" || s == "0" { return false }
        }
        return nil
    }
}
