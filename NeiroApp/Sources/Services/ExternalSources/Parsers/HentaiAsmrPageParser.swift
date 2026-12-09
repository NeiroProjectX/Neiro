import Foundation

// MARK: - 列表与详情解析

struct HentaiAsmrParsedListingWork: Sendable, Equatable {
    let postID: Int
    let plainTitle: String
    let title: String
    let pageURL: URL
    let coverURL: URL?
    let catalogRJ: String?
    let durationSeconds: Int?
    let isVideoPost: Bool
}

struct HentaiAsmrParsedListingPage: Sendable, Equatable {
    let works: [HentaiAsmrParsedListingWork]
    let totalPages: Int
}

/// hentaiasmr.moe HTML 页面（列表、搜索、标签归档与详情）的纯文本解析，本身不做任何网络访问。
enum HentaiAsmrPageParser {
    /// 主题每页固定展示 18 张卡片（3×6 / 2×9）。
    static let htmlPageSize = 18
    /// 解析输入的字节上限；超限直接放弃，避免正则在大页面上退化。
    static let maximumHTMLBytes = 2 * 1024 * 1024
    private static let siteHost = "hentaiasmr.moe"

    /// 从详情页 HTML 中提取本站 CDN 的分轨 MP3 地址，按轨号升序去重。
    /// 静态页常由前端 JS 注入配置，空结果由调用方回落模板探测。
    static func parseTrackURLs(html: String, postID: Int) -> [URL] {
        guard html.utf8.count <= maximumHTMLBytes else { return [] }
        // 只认实测形状 `https://cdn.hentaiasmr.moe/mf/{postID}/{n}.mp3`（n 为 1-based），
        // 放宽度量会把整轨变体与相邻作品的引用一并卷进来。
        let pattern = #"https://cdn\.hentaiasmr\.moe/mf/"#
            + String(postID)
            + #"/([0-9]{1,3})\.mp3(?![0-9A-Za-z])"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }

        let matches = regex.matches(in: html, range: NSRange(html.startIndex..<html.endIndex, in: html))
        var seenIndices = Set<Int>()
        var seenURLs = Set<String>()
        var found: [(index: Int, url: URL)] = []
        for match in matches {
            guard let urlRange = Range(match.range(at: 0), in: html),
                  let indexRange = Range(match.range(at: 1), in: html),
                  let index = Int(html[indexRange]),
                  let url = URL(string: String(html[urlRange])),
                  seenIndices.insert(index).inserted,
                  seenURLs.insert(url.absoluteString).inserted else { continue }
            found.append((index, url))
        }
        // 文档顺序即「首次出现」；去重先于排序，同轨号只保留最先引用的地址。
        return found.sorted { $0.index < $1.index }.map { $0.url }
    }

    /// 从详情页 HTML 中提取内联 JSON-LD 的 VideoObject.contentURL；不存在时返回空。
    /// 站点装了 RankMath，本应输出 schema，但实测无法确认其存在，因此解析失败一律按「没有」处理。
    static func parseJSONLDContentURLs(html: String) -> [URL] {
        guard html.utf8.count <= maximumHTMLBytes else { return [] }
        var urls: [URL] = []
        var seen = Set<String>()
        for body in jsonLDBodies(in: html) {
            for raw in contentURLStrings(in: body) {
                guard let url = URL(string: raw), url.scheme?.lowercased() == "https",
                      seen.insert(url.absoluteString).inserted else { continue }
                urls.append(url)
            }
        }
        return urls
    }

    /// 从 HentaiASMR 列表页（如 `?filter=longest`）HTML 中提取按展示顺序排列的 Post ID 与总页数。
    static func parseFilteredList(html: String) -> (postIDs: [Int], totalPages: Int) {
        guard html.utf8.count <= maximumHTMLBytes else { return ([], 1) }
        var postIDs: [Int] = []
        var seen = Set<Int>()
        // WP 主题卡片常见 `id="post-167076"`、`data-post-id="167076"` 或 `post-167076 ` 类名。
        if let idRegex = try? NSRegularExpression(
            pattern: #"(?:data-post-id\s*=\s*["']|id\s*=\s*["']post-|\bpost-)([0-9]{1,10})(?:["'\s])"#,
            options: [.caseInsensitive]
        ) {
            let fullRange = NSRange(html.startIndex..<html.endIndex, in: html)
            for match in idRegex.matches(in: html, range: fullRange) {
                guard let range = Range(match.range(at: 1), in: html),
                      let postID = Int(html[range]), postID > 0,
                      seen.insert(postID).inserted else { continue }
                postIDs.append(postID)
            }
        }

        let maxPage = parseMaxPageNumber(in: html)
        return (postIDs, maxPage)
    }

    /// 解析 `/?s=...` 搜索结果与 `/tag/...` 标签页中的 `<article>` 卡片及分页页数。
    static func parseListing(html: String, requestedPage: Int) throws -> HentaiAsmrParsedListingPage {
        guard html.utf8.count <= maximumHTMLBytes else {
            throw ExternalSourceError.invalidResponse
        }
        let blocks = articleBlocks(in: html)
        if blocks.isEmpty {
            let isArchiveOrSearchHTML = html.contains("wp-theme-retrotube")
                || html.contains("search-no-results")
                || html.contains("widget-title")
                || html.contains("id=\"searchform\"")
                || html.contains("no-results")
            guard isArchiveOrSearchHTML else {
                throw ExternalSourceError.invalidResponse
            }
            return HentaiAsmrParsedListingPage(works: [], totalPages: 1)
        }

        var seenIDs = Set<Int>()
        var works: [HentaiAsmrParsedListingWork] = []
        for block in blocks {
            guard let item = parseArticleCard(block), seenIDs.insert(item.postID).inserted else { continue }
            works.append(item)
        }
        guard !works.isEmpty else {
            throw ExternalSourceError.invalidResponse
        }
        let maxPage = max(max(requestedPage, 1), parseMaxPageNumber(in: html))
        return HentaiAsmrParsedListingPage(works: works, totalPages: maxPage)
    }

    // MARK: - 内部

    private static func parseMaxPageNumber(in html: String) -> Int {
        let searchRegion: String
        if let paginationStart = html.range(of: #"<div\b[^>]*class=["'][^"']*pagination[^"']*["'][^>]*>"#,
                                            options: [.regularExpression, .caseInsensitive]),
           let paginationEnd = html.range(of: "</div>", options: [.caseInsensitive],
                                          range: paginationStart.upperBound..<html.endIndex) {
            searchRegion = String(html[paginationStart.upperBound..<paginationEnd.lowerBound])
        } else {
            searchRegion = html
        }
        var maxPage = 1
        if let pageRegex = try? NSRegularExpression(
            pattern: #"/page/([0-9]{1,5})(?:[/?#"']|$)"#,
            options: [.caseInsensitive]
        ) {
            let fullRange = NSRange(searchRegion.startIndex..<searchRegion.endIndex, in: searchRegion)
            for match in pageRegex.matches(in: searchRegion, range: fullRange) {
                guard let range = Range(match.range(at: 1), in: searchRegion),
                      let pageNum = Int(searchRegion[range]), pageNum > maxPage else { continue }
                maxPage = pageNum
            }
        }
        return maxPage
    }

    private static func articleBlocks(in html: String) -> [String] {
        var blocks: [String] = []
        var cursor = html.startIndex
        while let openRange = html.range(of: "<article", options: [.caseInsensitive], range: cursor..<html.endIndex),
              let closeRange = html.range(of: "</article>", options: [.caseInsensitive], range: openRange.upperBound..<html.endIndex) {
            blocks.append(String(html[openRange.lowerBound..<closeRange.upperBound]))
            cursor = closeRange.upperBound
        }
        return blocks
    }

    private static func parseArticleCard(_ block: String) -> HentaiAsmrParsedListingWork? {
        guard let tagEnd = block.firstIndex(of: ">") else { return nil }
        let openingTag = String(block[...tagEnd])
        let classAttr = attributeValue(named: "class", in: openingTag) ?? ""
        guard let postID = extractPostID(in: openingTag, classAttr: classAttr), postID > 0 else { return nil }

        let anchorPattern = #"<a\b[^>]*>"#
        guard let anchorRegex = try? NSRegularExpression(pattern: anchorPattern, options: [.caseInsensitive]),
              let anchorMatch = anchorRegex.firstMatch(in: block, range: NSRange(block.startIndex..<block.endIndex, in: block)),
              let anchorRange = Range(anchorMatch.range, in: block) else {
            return nil
        }
        let anchorTag = String(block[anchorRange])
        guard let rawHref = urlAttributeValue(named: "href", in: anchorTag),
              let pageURL = URL(string: rawHref),
              pageURL.scheme?.lowercased() == "https",
              pageURL.host?.lowercased() == siteHost else {
            return nil
        }

        let headerTitle = firstCapture(
            pattern: #"<header\b[^>]*class=["'][^"']*entry-header[^"']*["'][^>]*>\s*<span>(.*?)</span>"#,
            in: block
        )
        let rawTitle = headerTitle ?? attributeValue(named: "title", in: anchorTag) ?? ""
        let plainTitle = HentaiAsmrHTMLText.plainTitle(rawTitle)
        guard !plainTitle.isEmpty else { return nil }

        let classTokens = Set(classAttr.lowercased().split(whereSeparator: \.isWhitespace).map(String.init))
        let isVideoClass = classTokens.contains("tag-video") || classTokens.contains("category-video")
        let isVideoTitle = plainTitle.range(of: #"^\s*\[v[io]deo\]"#, options: [.regularExpression, .caseInsensitive]) != nil
        let isVideoPost = isVideoClass || isVideoTitle

        let title = HentaiAsmrHTMLText.stripRJPrefix(plainTitle)
        let rjSpanText = firstCapture(
            pattern: #"<span\b[^>]*class=["'][^"']*rjcodes[^"']*["'][^>]*>(.*?)</span>"#,
            in: block
        ).map(HentaiAsmrHTMLText.plainTitle)
        let catalogRJ = rjSpanText.flatMap { ExternalRJPattern.normalized($0) ?? ExternalRJPattern.firstMatch(in: $0) }
            ?? ExternalRJPattern.normalized(pageURL.lastPathComponent)
            ?? ExternalRJPattern.firstMatch(in: pageURL.lastPathComponent)
            ?? ExternalRJPattern.firstMatch(in: plainTitle)

        let coverURL = extractCoverURL(in: block)
        let durationText = firstCapture(
            pattern: #"<span\b[^>]*class=["'][^"']*duration[^"']*["'][^>]*>(.*?)</span>"#,
            in: block
        ).map(HentaiAsmrHTMLText.plainTitle)
        let durationSeconds = durationText.flatMap(parseClockDurationSeconds)

        return HentaiAsmrParsedListingWork(
            postID: postID,
            plainTitle: plainTitle,
            title: title,
            pageURL: pageURL,
            coverURL: coverURL,
            catalogRJ: catalogRJ,
            durationSeconds: durationSeconds,
            isVideoPost: isVideoPost
        )
    }

    private static func extractPostID(in openingTag: String, classAttr: String) -> Int? {
        if let raw = attributeValue(named: "data-post-id", in: openingTag), let id = Int(raw) {
            return id
        }
        if let rawID = attributeValue(named: "id", in: openingTag),
           rawID.lowercased().hasPrefix("post-"),
           let id = Int(rawID.dropFirst(5)) {
            return id
        }
        for token in classAttr.split(whereSeparator: \.isWhitespace) where token.lowercased().hasPrefix("post-") {
            if let id = Int(token.dropFirst(5)) {
                return id
            }
        }
        return nil
    }

    private static func extractCoverURL(in block: String) -> URL? {
        guard let imgRegex = try? NSRegularExpression(pattern: #"<img\b[^>]*>"#, options: [.caseInsensitive]),
              let match = imgRegex.firstMatch(in: block, range: NSRange(block.startIndex..<block.endIndex, in: block)),
              let range = Range(match.range, in: block) else {
            return nil
        }
        let imgTag = String(block[range])
        for candidate in [urlAttributeValue(named: "data-src", in: imgTag), urlAttributeValue(named: "src", in: imgTag)] {
            guard let raw = candidate, let url = URL(string: raw),
                  url.scheme?.lowercased() == "https", url.host != nil else { continue }
            return url
        }
        return nil
    }

    private static func parseClockDurationSeconds(_ text: String) -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let rawParts = trimmed.split(separator: ":")
        let values = rawParts.compactMap { Int($0) }
        guard !values.isEmpty, values.count == rawParts.count, values.allSatisfy({ $0 >= 0 }) else { return nil }
        switch values.count {
        case 2:
            let (m, o1) = values[0].multipliedReportingOverflow(by: 60)
            let (total, o2) = m.addingReportingOverflow(values[1])
            return (!o1 && !o2 && total > 0 && Double(total) <= APINumericBounds.maximumSeconds) ? total : nil
        case 3:
            let (h, o1) = values[0].multipliedReportingOverflow(by: 3_600)
            let (m, o2) = values[1].multipliedReportingOverflow(by: 60)
            let (hm, o3) = h.addingReportingOverflow(m)
            let (total, o4) = hm.addingReportingOverflow(values[2])
            return (!o1 && !o2 && !o3 && !o4 && total > 0 && Double(total) <= APINumericBounds.maximumSeconds) ? total : nil
        default:
            return nil
        }
    }

    private static func urlAttributeValue(named name: String, in tag: String) -> String? {
        guard let raw = rawAttributeValue(named: name, in: tag) else { return nil }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&#038;", with: "&")
    }

    private static func attributeValue(named name: String, in tag: String) -> String? {
        rawAttributeValue(named: name, in: tag).map(HentaiAsmrHTMLText.plainTitle)
    }

    private static func rawAttributeValue(named name: String, in tag: String) -> String? {
        let escaped = NSRegularExpression.escapedPattern(for: name)
        let pattern = #"(?:^|\s)"# + escaped + #"\s*=\s*(?:"([^"]*)"|'([^']*)')"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: tag, range: NSRange(tag.startIndex..<tag.endIndex, in: tag)) else {
            return nil
        }
        for group in [1, 2] {
            let nsRange = match.range(at: group)
            if nsRange.location != NSNotFound, let range = Range(nsRange, in: tag) {
                return String(tag[range])
            }
        }
        return nil
    }

    private static func firstCapture(pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return String(text[range])
    }

    /// 逐段切出 JSON-LD 的 `<script>` 内容：先匹配开标签，再线性查找闭合标签，
    /// 避免跨整篇文档使用惰性量词导致正则回溯退化。
    private static func jsonLDBodies(in html: String) -> [String] {
        // 开标签属性文本有界，型别判定只在这个小片段上做，因此属性顺序、引号与空白都不影响结果。
        guard let openRegex = try? NSRegularExpression(pattern: #"<script\b[^>]{0,512}>"#,
                                                       options: [.caseInsensitive]),
              let typeRegex = try? NSRegularExpression(pattern: #"type\s*=\s*["']?application/ld\+json"#,
                                                       options: [.caseInsensitive]) else { return [] }

        var bodies: [String] = []
        var cursor = html.startIndex
        let fullRange = NSRange(html.startIndex..<html.endIndex, in: html)
        for match in openRegex.matches(in: html, range: fullRange) {
            guard let tagRange = Range(match.range(at: 0), in: html), tagRange.lowerBound >= cursor else { continue }
            let tag = String(html[tagRange])
            let tagRangeInTag = NSRange(tag.startIndex..<tag.endIndex, in: tag)
            guard typeRegex.firstMatch(in: tag, range: tagRangeInTag) != nil else { continue }
            // 找不到闭合标签说明后面已无 JSON-LD 块，停止而不是逐个重扫文档尾部。
            guard let closeRange = html.range(of: "</script>", options: [.caseInsensitive],
                                              range: tagRange.upperBound..<html.endIndex) else { break }
            bodies.append(String(html[tagRange.upperBound..<closeRange.lowerBound]))
            cursor = closeRange.upperBound
        }
        return bodies
    }

    private static func contentURLStrings(in json: String) -> [String] {
        guard let root = try? JSONSerialization.jsonObject(with: Data(json.utf8)) else { return [] }
        var found: [String] = []
        collect(from: root, into: &found)
        return found
    }

    /// JSON-LD 常把对象塞进 `@graph` 数组，所以按键名递归遍历，不假定顶层结构。
    /// 数组按原顺序、字典按键名排序，使轨号分配不随字典迭代顺序变化。
    private static func collect(from node: Any, into found: inout [String]) {
        if let array = node as? [Any] {
            for element in array { collect(from: element, into: &found) }
        } else if let dictionary = node as? [String: Any] {
            for key in dictionary.keys.sorted() {
                guard let value = dictionary[key] else { continue }
                if key == "contentURL", let text = value as? String { found.append(text) }
                collect(from: value, into: &found)
            }
        }
    }
}
