import Foundation

/// 剪贴板中匹配出的作品标识结果。
struct RJMatchResult: Equatable, Sendable {
    /// 纯数字 ID，供 API 查询使用（例如 1254820）
    let id: Int
    /// 规整的作品编号（保留原始 RJ/VJ/BJ 前缀与位数，例如 "RJ123456"、"VJ012345"、"RJ01254820"）
    let rjCode: String
    /// 原始匹配到的文本片段
    let rawMatched: String

    init(id: Int, rjCode: String, rawMatched: String) {
        self.id = id
        self.rjCode = rjCode
        self.rawMatched = rawMatched
    }
}

/// 识别与提取剪贴板文本中的作品编号（ASMR.one 作品链接、DLsite 链接及显式 RJ/VJ/BJ 编号）。
enum RJClipboardMatcher {
    private static let asmrDomainPattern = #"(?<![0-9a-zA-Z-])(?:[a-z0-9-]+\.)*(?:asmr\.one|asmr-(?:100|200|300)\.com)"#

    // 1. ASMR.one 作品链接：/work/RJ123456、/work/123456 及 /work?id=...（含 100/200/300 镜像）
    private static let asmrOnePathRegex: NSRegularExpression? = {
        try? NSRegularExpression(pattern: #"(?i)\#(asmrDomainPattern)\/(?:[^\s?#]*\/)?work\/(RJ|VJ|BJ)?(\d{6,8})(?![0-9a-zA-Z])"#)
    }()

    private static let asmrOneQueryRegex: NSRegularExpression? = {
        try? NSRegularExpression(pattern: #"(?i)\#(asmrDomainPattern)\/(?:[^\s?#]*\/)?work\/?\?(?:[^\s#]*&)?id=(RJ|VJ|BJ)?(\d{6,8})(?![0-9a-zA-Z])"#)
    }()

    // 2. DLsite 链接：如 https://www.dlsite.com/maniax/work/=/product_id/RJ01254820.html
    private static let dlsiteRegex: NSRegularExpression? = {
        try? NSRegularExpression(pattern: #"(?i)(?<![0-9a-zA-Z-])(?:[a-z0-9-]+\.)*dlsite\.com\/[^\s]*?(RJ|VJ|BJ)(\d{6,8})(?![0-9a-zA-Z])"#)
    }()

    // 3. 显式编号：RJ\d{6,8}、VJ\d{6,8}、BJ\d{6,8}（大小写不敏感；不匹配裸数字）
    private static let prefixedCodeRegex: NSRegularExpression? = {
        try? NSRegularExpression(pattern: #"(?i)(?<![0-9a-zA-Z])(RJ|VJ|BJ)(\d{6,8})(?![0-9a-zA-Z])"#)
    }()

    /// 尝试从文本中解析首个作品信息。
    static func match(_ text: String?) -> RJMatchResult? {
        guard let text, !text.isEmpty else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 4096 else { return nil }

        let nsString = trimmed as NSString
        let fullRange = NSRange(location: 0, length: nsString.length)

        let orderedRegexes = [
            asmrOnePathRegex,
            asmrOneQueryRegex,
            dlsiteRegex,
            prefixedCodeRegex
        ]

        for regex in orderedRegexes {
            if let regex,
               let match = regex.firstMatch(in: trimmed, options: [], range: fullRange),
               let result = makeResult(from: match, in: nsString) {
                return result
            }
        }

        return nil
    }

    private static func makeResult(from match: NSTextCheckingResult, in nsString: NSString) -> RJMatchResult? {
        guard match.numberOfRanges >= 3 else { return nil }
        let digitsRange = match.range(at: 2)
        guard digitsRange.location != NSNotFound else { return nil }
        let digits = nsString.substring(with: digitsRange)
        guard let id = Int(digits), id > 0 else { return nil }

        let rjCode: String
        let prefixRange = match.range(at: 1)
        if prefixRange.location != NSNotFound {
            let prefix = nsString.substring(with: prefixRange).uppercased()
            rjCode = "\(prefix)\(digits)"
        } else {
            rjCode = id <= 999_999
                ? String(format: "RJ%06d", id)
                : String(format: "RJ%08d", id)
        }

        let rawMatched = nsString.substring(with: match.range(at: 0))
        return RJMatchResult(id: id, rjCode: rjCode, rawMatched: rawMatched)
    }
}
