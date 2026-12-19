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

    /// 从 `[YYYY-MM-DD]` 前缀提取标准日期串，供归档音源按最新日期排序与清洗标题。
    static func leadingBracketDate(in rawName: String) -> String? {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        let bytes = Array(trimmed.utf8)
        guard bytes.count >= 12,
              bytes[0] == 0x5B, // '['
              bytes[5] == 0x2D, // '-'
              bytes[8] == 0x2D, // '-'
              bytes[11] == 0x5D // ']'
        else {
            return nil
        }
        let digitIndices = [1, 2, 3, 4, 6, 7, 9, 10]
        guard digitIndices.allSatisfy({ (0x30...0x39).contains(bytes[$0]) }) else {
            return nil
        }
        let month = Int(bytes[6] - 0x30) * 10 + Int(bytes[7] - 0x30)
        let day = Int(bytes[9] - 0x30) * 10 + Int(bytes[10] - 0x30)
        guard (1...12).contains(month), (1...31).contains(day) else {
            return nil
        }
        return String(decoding: bytes[1..<11], as: UTF8.self)
    }

    /// 剥离录播文件名前导 `[YYYY-MM-DD]` 与末尾频道水印（仅当命中上述前后缀时裁剪，以免改动普通文件名）。
    static func cleanedArchiveTrackTitle(rawName: String) -> String {
        let nsName = rawName as NSString
        let ext = nsName.pathExtension
        let hasKnownExtension = !ext.isEmpty && TrackNodeFileStyle.knownExtensions.contains(ext.lowercased())
        var stem = hasKnownExtension ? nsName.deletingPathExtension : rawName
        var didStrip = false

        if leadingBracketDate(in: stem) != nil, let closeBracket = stem.firstIndex(of: "]") {
            stem = String(stem[stem.index(after: closeBracket)...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            didStrip = true
        }

        let lowerWatermark = "tg@rainingasmr"
        let lowerHashWatermark = "#tg@rainingasmr"
        while true {
            let trimmed = stem.trimmingCharacters(in: .whitespacesAndNewlines)
            let lowered = trimmed.lowercased()
            if lowered.hasSuffix(lowerHashWatermark) {
                stem = String(trimmed.dropLast(lowerHashWatermark.count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                didStrip = true
            } else if lowered.hasSuffix(lowerWatermark) {
                stem = String(trimmed.dropLast(lowerWatermark.count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                didStrip = true
            } else {
                if didStrip { stem = trimmed }
                break
            }
        }

        guard didStrip, !stem.isEmpty else { return rawName }
        return hasKnownExtension ? "\(stem).\(ext)" : stem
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
