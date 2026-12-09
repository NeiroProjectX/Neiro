import Foundation

/// 只为已知站点别名提供展示标题；普通目录保留原始名字。
enum AListDisplayName {
    /// 判断目录是否为站点元数据而非作品，供搜索与浏览过滤。
    static func isMetadataDirectory(_ rawName: String) -> Bool {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return metadataNames.contains(name) || name.hasSuffix("说明") || name.hasSuffix("日志")
    }

    /// 返回展示用标题；无法识别时返回原名。
    static func presented(rawName: String) -> String {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard rawName.utf8.elementsEqual(trimmed.utf8) else { return rawName }
        let lowered = rawName.lowercased()

        switch shard(in: lowered) {
        case .numbered(let index): return "音声合集 \(index)"
        case .unnumbered: return "音声合集"
        case .notAShard: break
        }

        if let language = languageNames[lowered] {
            return "\(language)音声"
        }
        if let year = yearString(in: lowered) {
            return "\(year) 年"
        }
        // 番号目录直接作为标题，不展示路径。
        if ExternalRJPattern.matches(rawName) {
            return rawName.uppercased()
        }
        return rawName
    }

    // MARK: - 内部

    private enum ShardMatch {
        case notAShard
        case unnumbered
        case numbered(Int)
    }

    private static let metadataNames: Set<String> = [
        "readme.md", "readme", "更新日志", "使用说明", "说明", "sitemap"
    ]

    private static let languageNames: [String: String] = [
        "english": "英语", "jp": "日语", "japanese": "日语",
        "中文音声": "中文", "日韩音声": "日韩", "英语音声": "英语"
    ]

    /// 识别 `asmr` 及带 1–2 位数字序号（如 `asmr1`、`asmr-3`）的分片目录。
    private static func shard(in lowered: String) -> ShardMatch {
        if lowered == "asmr" { return .unnumbered }
        guard lowered.hasPrefix("asmr") else { return .notAShard }
        let suffix = lowered.dropFirst(4).drop(while: { $0 == "-" || $0 == "_" || $0 == " " })
        guard (1...2).contains(suffix.utf8.count), suffix.utf8.allSatisfy({ (0x30...0x39).contains($0) }),
              let value = Int(suffix) else { return .notAShard }
        return .numbered(value)
    }

    /// 识别四位年份，接受 `2024` 与 `asmr2024` 两种写法。
    private static func yearString(in lowered: String) -> String? {
        let digits = lowered.hasPrefix("asmr") ? String(lowered.dropFirst(4)) : lowered
        guard digits.utf8.count == 4, digits.utf8.allSatisfy({ (0x30...0x39).contains($0) }),
              let year = Int(digits), (2000...2100).contains(year) else { return nil }
        return String(year)
    }
}
