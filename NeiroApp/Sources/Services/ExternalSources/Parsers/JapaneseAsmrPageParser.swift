import Foundation

struct JapaneseAsmrParsedWork: Sendable, Equatable {
    let postID: Int
    let title: String
    let pageURL: URL
    let coverURL: URL?
    let catalogRJ: String?
    let publishedDate: String?
    let updatedDate: String?
    let modifiedAt: Date?
    let tags: [String]
    let mediaURL: URL?
    let chapters: [ExternalAudioChapter]
}

struct JapaneseAsmrParsedPage: Sendable, Equatable {
    let works: [JapaneseAsmrParsedWork]
    let totalPages: Int
}

/// 只解析本站明确的作品卡片和本篇播放器，不把广告、推荐区或章节当成作品文件。
enum JapaneseAsmrPageParser {
    static let pageSize = 14
    private static let siteHost = "japaneseasmr.com"
    private static let mediaHost = "v.weeab0o.xyz"

    static func parseListing(html: String, requestedPage: Int) throws -> JapaneseAsmrParsedPage {
        let document = try cleaned(html)
        let cards = try elements("li", in: document, className: "site-archive-post")
        guard !cards.isEmpty else {
            let emptySearch = try tags("body", in: document).contains { hasClass("search-no-results", attributes: $0) }
            let container = try elements("ul", in: document, className: "site-archive-posts")
            guard emptySearch, !container.isEmpty else { throw malformed("work cards") }
            return JapaneseAsmrParsedPage(works: [], totalPages: 1)
        }
        var seen = Set<Int>()
        let works = try cards.map { card -> JapaneseAsmrParsedWork in
            guard let heading = try elements("h2", in: card.body, className: "entry-title").first,
                  let anchor = try elements("a", in: heading.body).first,
                  let rawPage = anchor.attributes["href"],
                  let pageURL = try httpsURL(rawPage, host: siteHost),
                  let postID = postID(in: pageURL), seen.insert(postID).inserted else {
                throw malformed("work identity")
            }
            let title = try plainText(anchor.body)
            guard !title.isEmpty else { throw malformed("work title") }
            let image = try tags("img", in: card.body).first
            let cover = try imageURL(image)
            let meta = try elements("p", in: card.body, className: "entry-tagline").first?.body ?? ""
            return JapaneseAsmrParsedWork(
                postID: postID, title: title, pageURL: pageURL, coverURL: cover,
                catalogRJ: try catalogRJ(coverURL: cover, text: card.body),
                publishedDate: try publicationDate(in: meta), updatedDate: nil, modifiedAt: nil,
                tags: try linkTexts(in: meta), mediaURL: nil, chapters: [])
        }
        let pagination = try elements("nav", in: document, className: "pagination").first
        let pageLinks = try pagination.map { try elements("a", in: $0.body, className: "page-numbers") } ?? []
        var pageNumbers = [requestedPage]
        for link in pageLinks {
            guard let rawURL = link.attributes["href"],
                  let url = try httpsURL(rawURL, host: siteHost) else { throw malformed("pagination URL") }
            let path = url.path.split(separator: "/")
            if path.isEmpty { pageNumbers.append(1) }
            else if path.count == 2, path[0] == "page", let number = positiveInteger(String(path[1])) {
                pageNumbers.append(number)
            } else { throw malformed("pagination path") }
        }
        return JapaneseAsmrParsedPage(works: works, totalPages: pageNumbers.max() ?? requestedPage)
    }

    static func parseDetail(html: String, pageURL: URL) throws -> JapaneseAsmrParsedWork {
        guard let postID = postID(in: pageURL) else { throw malformed("detail identity") }
        let document = try cleaned(html)
        guard let heading = try elements("h1", in: document, className: "page-title").first,
              let content = try elements("div", in: document, className: "entry-content").first else {
            throw malformed("detail content")
        }
        let title = try plainText(heading.body)
        guard !title.isEmpty else { throw malformed("detail title") }
        let videos = try elements("video", in: content.body)
            .filter { $0.attributes["descr"] == "本編" }
        let audio = try tags("audio", in: content.body).filter { $0["id"] == "audio" }
        var rawMedia = audio.compactMap { $0["src"] }
        for video in videos { rawMedia += try tags("source", in: video.body).compactMap { $0["src"] } }
        var mediaURLs = Set<URL>()
        for raw in rawMedia {
            guard let url = try httpsURL(raw, host: mediaHost), url.pathExtension.lowercased() == "m3u8" else {
                throw malformed("main audio URL")
            }
            mediaURLs.insert(url)
        }
        guard mediaURLs.count <= 1 else { throw malformed("ambiguous main audio") }
        let cover = try httpsURL(videos.first?.attributes["poster"])
            ?? imageURL(try tags("img", in: content.body).first)
        let prefix = String(document[..<heading.range.lowerBound])
        let meta = try elements("p", in: prefix, className: "entry-tagline").last?.body ?? ""
        let japaneseTags = try capture(#"(?m)^DLSITE JP TAGS\s*=\s*([^\r\n<]+)"#, in: html)
        let tagSection = try elements("p", in: document, className: "post-tags").first?.body ?? ""
        let genres: [String]
        if let japaneseTags {
            genres = japaneseTags.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        } else { genres = try linkTexts(in: tagSection) }
        let modified = try tags("meta", in: document)
            .first { $0["property"] == "article:modified_time" }?["content"]
        let mediaURL = mediaURLs.first
        let rj = try videos.compactMap { $0.attributes["title"].flatMap(ExternalRJPattern.normalized) }.first
            ?? mediaURL.flatMap { ExternalRJPattern.normalized($0.deletingPathExtension().lastPathComponent) }
            ?? catalogRJ(coverURL: cover, text: content.body)
        let updated = try capture(#"\bLast\s+update:\s*([0-9]{4}/[0-9]{2}/[0-9]{2})\b"#,
                                  in: plainText(content.body))
        var seenTags = Set<String>()
        return JapaneseAsmrParsedWork(
            postID: postID, title: title, pageURL: pageURL, coverURL: cover, catalogRJ: rj,
            publishedDate: try publicationDate(in: meta), updatedDate: updated,
            modifiedAt: modified.flatMap(isoDate),
            tags: genres.filter { seenTags.insert($0).inserted }, mediaURL: mediaURL,
            chapters: try audioChapters(in: content.body))
    }

    private static func audioChapters(in html: String) throws -> [ExternalAudioChapter] {
        let tables = try elements("table", in: html).filter { $0.attributes["id"] == "basic-chapter-playlist" }
        guard let table = tables.first else { return [] }
        guard tables.count == 1 else { throw malformed("chapter table identity") }
        let anchors = try elements("a", in: table.body)
        let titles = anchors.filter { $0.attributes["data-track-title"] != nil }
        guard !titles.isEmpty || !anchors.contains(where: { $0.attributes["data-value"] != nil }) else {
            throw malformed("chapter titles")
        }
        var chapters: [ExternalAudioChapter] = []
        for anchor in titles {
            let title = (anchor.attributes["data-track-title"] ?? "")
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard !title.isEmpty, let rawTime = anchor.attributes["data-value"],
                  let seconds = Double(rawTime), seconds.isFinite,
                  (0...APINumericBounds.maximumSeconds).contains(seconds),
                  chapters.last.map({ $0.startTime <= seconds }) ?? true else {
                throw malformed("chapter title or start time")
            }
            if let previous = chapters.last, previous.title == title, previous.startTime == seconds { continue }
            chapters.append(ExternalAudioChapter(title: title, startTime: seconds))
        }
        return chapters
    }

    static func postID(in url: URL) -> Int? {
        guard url.scheme == "https", url.host?.lowercased() == siteHost,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else { return nil }
        let path = url.path.split(separator: "/")
        guard path.count == 1 else { return nil }
        return positiveInteger(String(path[0]))
    }

    private struct Element {
        let attributes: [String: String]
        let body: String
        let range: Range<String.Index>
    }

    /// 只平衡目标标签，保留内部嵌套；页内脚本和注释已在进入前剔除。
    private static func elements(_ name: String, in html: String, className: String? = nil) throws -> [Element] {
        let pattern = "</?" + name + #"\b(?:[^\"'<>]|\"[^\"]*\"|'[^']*')*>"#
        var result: [Element] = []
        var start: Range<String.Index>?
        var attributes: [String: String] = [:]
        var depth = 0
        for match in try matches(pattern, in: html) {
            guard let range = Range(match.range, in: html) else { throw malformed("HTML range") }
            let raw = String(html[range])
            if raw.hasPrefix("</") {
                guard depth > 0 else { continue }
                depth -= 1
                if depth == 0, let opening = start {
                    result.append(Element(attributes: attributes,
                                          body: String(html[opening.upperBound..<range.lowerBound]),
                                          range: opening.lowerBound..<range.upperBound))
                    start = nil
                }
            } else if depth > 0 { depth += 1 }
            else {
                let values = try tagAttributes(raw)
                guard className.map({ hasClass($0, attributes: values) }) ?? true else { continue }
                start = range
                attributes = values
                depth = 1
            }
        }
        guard depth == 0 else { throw malformed("unclosed " + name) }
        return result
    }

    private static func tags(_ name: String, in html: String) throws -> [[String: String]] {
        let pattern = "<" + name + #"\b(?:[^\"'<>]|\"[^\"]*\"|'[^']*')*>"#
        return try matches(pattern, in: html).map { match in
            guard let range = Range(match.range, in: html) else { throw malformed("HTML tag") }
            return try tagAttributes(String(html[range]))
        }
    }

    private static func tagAttributes(_ tag: String) throws -> [String: String] {
        let pattern = #"([A-Za-z_:][A-Za-z0-9_.:-]*)\s*=\s*(?:\"([^\"]*)\"|'([^']*)'|([^\s\"'=<>`]+))"#
        var attributes: [String: String] = [:]
        for match in try matches(pattern, in: tag) {
            guard let keyRange = Range(match.range(at: 1), in: tag),
                  let valueRange = (2...4).compactMap({ Range(match.range(at: $0), in: tag) }).first else {
                throw malformed("HTML attribute")
            }
            let key = tag[keyRange].lowercased()
            if attributes[key] == nil { attributes[key] = try decodedEntities(String(tag[valueRange])) }
        }
        return attributes
    }

    private static func hasClass(_ name: String, attributes: [String: String]) -> Bool {
        attributes["class"]?.split(whereSeparator: \.isWhitespace).contains(Substring(name)) == true
    }

    private static func cleaned(_ html: String) throws -> String {
        guard html.utf8.count <= ExternalHTTPValidator.maximumBodyBytes else { throw malformed("HTML size") }
        let pattern = #"<!--.*?-->|<script\b[^>]*>.*?</script\s*>|<style\b[^>]*>.*?</style\s*>"#
        return try replacing(pattern, in: html, with: "")
    }

    private static func plainText(_ html: String) throws -> String {
        try decodedEntities(replacing(#"<[^>]*>"#, in: html, with: " "))
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func decodedEntities(_ text: String) throws -> String {
        let named: [String: String] = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'",
            "nbsp": " ", "hellip": "…", "ndash": "–", "mdash": "—", "lsquo": "‘", "rsquo": "’",
            "ldquo": "“", "rdquo": "”", "hearts": "♥", "copy": "©", "reg": "®"]
        var result = text
        for match in try matches(#"&(#x[0-9a-f]+|#[0-9]+|[a-z]+);"#, in: text).reversed() {
            guard let entityRange = Range(match.range(at: 1), in: text),
                  let range = Range(match.range, in: result) else { throw malformed("HTML entity") }
            let key = String(text[entityRange])
            let value: String?
            if key.lowercased().hasPrefix("#x") {
                value = UInt32(key.dropFirst(2), radix: 16).flatMap(UnicodeScalar.init).map(String.init)
            } else if key.hasPrefix("#") {
                value = UInt32(key.dropFirst()).flatMap(UnicodeScalar.init).map(String.init)
            } else { value = named[key] }
            if let value { result.replaceSubrange(range, with: value) }
        }
        return result
    }

    private static func httpsURL(_ raw: String?, host: String? = nil) throws -> URL? {
        guard let raw else { return nil }
        guard let url = URL(string: raw), url.scheme?.lowercased() == "https", url.host?.isEmpty == false,
              url.user == nil, url.password == nil,
              host.map({ url.host?.lowercased() == $0 }) ?? true else { throw malformed("HTTPS URL") }
        return url
    }

    private static func imageURL(_ image: [String: String]?) throws -> URL? {
        guard let image else { return nil }
        if let lazy = image["data-src"] { return try httpsURL(lazy) }
        guard let src = image["src"], !src.hasPrefix("data:") else { return nil }
        return try httpsURL(src)
    }

    private static func catalogRJ(coverURL: URL?, text: String) throws -> String? {
        if let coverURL, let value = try capture(#"^(RJ[0-9]{6,8})_img_main\.[a-z]+$"#,
                                                in: coverURL.lastPathComponent) { return ExternalRJPattern.normalized(value) }
        let values = try matches(#"\[(RJ[0-9]{6,8})\]"#, in: text).compactMap { match in
            Range(match.range(at: 1), in: text).flatMap { ExternalRJPattern.normalized(String(text[$0])) }
        }
        let unique = Set(values)
        return unique.count == 1 ? unique.first : nil
    }

    private static func publicationDate(in html: String) throws -> String? {
        try tags("time", in: html).first?["datetime"]
    }

    private static func linkTexts(in html: String) throws -> [String] {
        try elements("a", in: html).map { try plainText($0.body) }.filter { !$0.isEmpty }
    }

    private static func positiveInteger(_ raw: String) -> Int? {
        guard !raw.isEmpty, raw.utf8.allSatisfy({ (48...57).contains($0) }),
              let value = Int(raw), value > 0, String(value) == raw else { return nil }
        return value
    }

    private static func isoDate(_ raw: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let value = formatter.date(from: raw) { return value }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: raw)
    }

    private static func capture(_ pattern: String, in text: String) throws -> String? {
        guard let match = try matches(pattern, in: text).first,
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }

    private static func matches(_ pattern: String, in text: String) throws -> [NSTextCheckingResult] {
        try NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators])
            .matches(in: text, range: NSRange(text.startIndex..., in: text))
    }

    private static func replacing(_ pattern: String, in text: String, with value: String) throws -> String {
        try NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators])
            .stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: value)
    }

    private static func malformed(_ field: String) -> ExternalSourceError {
        .malformedResponse(endpoint: "JapaneseASMR HTML", field: field)
    }
}
