import Foundation

// MARK: - 详情页解析

/// hentaiasmr.moe 详情页的纯文本解析，本身不做任何网络访问。
/// 实测详情页的播放器配置由前端 JavaScript 注入，静态 HTML 里通常没有 MP3 列表，
/// 因此空结果不是异常，而是调用方回落到 URL 模板探测的正常分支。
enum HentaiAsmrPageParser {
    /// 解析输入的字节上限；超限直接放弃，避免正则在大页面上退化。
    static let maximumHTMLBytes = 2 * 1024 * 1024

    /// 从详情页 HTML 中提取本站 CDN 的分轨 MP3 地址，按轨号升序去重。
    /// 空结果是预期分支之一：分轨列表常由前端 JS 注入，静态 HTML 里根本没有。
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

    // MARK: 内部

    /// 逐段切出 JSON-LD 的 `<script>` 内容：先匹配开标签，再线性查找闭合标签。
    /// 不用跨整篇文档的惰性量词，因为那正是回溯灾难的来源。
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
