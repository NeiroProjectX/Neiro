import Foundation

struct TimedSubtitle: Identifiable, Equatable, Sendable {
    let id: Int
    let index: Int
    let start: Double
    let end: Double
    let text: String
}

struct SubtitleDocument: Equatable, Sendable {
    let entries: [TimedSubtitle]
    let rawText: String
    let isSynchronized: Bool
    let diagnostics: [String]
    var detectedEncoding: SubtitleTextEncoding?

    init(entries: [TimedSubtitle], rawText: String? = nil,
         isSynchronized: Bool = true, diagnostics: [String] = [],
         detectedEncoding: SubtitleTextEncoding? = nil) {
        self.entries = entries
        self.rawText = rawText ?? entries.map(\.text).joined(separator: "\n")
        self.isSynchronized = isSynchronized
        self.diagnostics = diagnostics
        self.detectedEncoding = detectedEncoding
    }

    /// 字幕间隙保留上一句高亮；普通文本不参与播放时间线。
    func index(at time: Double) -> Int? {
        guard isSynchronized, time.isFinite, !entries.isEmpty else { return nil }
        var lower = 0
        var upper = entries.count - 1
        var result: Int?
        while lower <= upper {
            let middle = (lower + upper) / 2
            if entries[middle].start <= time {
                result = middle
                lower = middle + 1
            } else {
                upper = middle - 1
            }
        }
        return result
    }

    /// 末行结束时间（秒）；非同步字幕或无有效正值时为 nil，供时长守门使用。
    var endingSeconds: Double? {
        guard isSynchronized, let value = entries.map(\.end).max(), value.isFinite, value > 0 else { return nil }
        return value
    }

    static let empty = SubtitleDocument(entries: [], isSynchronized: false)
}

enum SubtitleParser {
    static func parse(_ content: String, fileExtension: String? = nil) -> SubtitleDocument {
        switch fileExtension?.lowercased() {
        case "lrc": return parseLRC(content)
        case "srt": return parseSRT(content)
        case "vtt": return parseVTT(content)
        default: break
        }
        let normalized = normalizedText(content)
        let trimmed = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("WEBVTT") { return parseVTT(content) }
        if normalized.range(of: #"(?m)^\s*\[(?:\d+:\d{2}(?::\d{2}\.\d+|[.:]\d+)?|offset:[^\]]+)\]"#,
                            options: .regularExpression) != nil {
            return parseLRC(content)
        }
        if normalized.contains("-->") { return parseSRT(content) }
        return SubtitleDocument(entries: [], rawText: content, isSynchronized: false)
    }

    static func parseSRT(_ content: String) -> SubtitleDocument {
        parseTimedBlocks(content, isVTT: false)
    }

    static func parseVTT(_ content: String) -> SubtitleDocument {
        parseTimedBlocks(content, isVTT: true)
    }

    static func parseLRC(_ content: String) -> SubtitleDocument {
        var cues: [(start: Double, text: String, line: Int)] = []
        var diagnostics: [String] = []
        var offsetMilliseconds: Double = 0
        var hasOffset = false

        for (lineIndex, line) in normalizedText(content).components(separatedBy: "\n").enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            var rest = trimmed[...]
            guard !rest.isEmpty else { continue }
            var timestamps: [Double] = []
            while rest.hasPrefix("["), let closing = rest.firstIndex(of: "]") {
                let tag = String(rest[rest.index(after: rest.startIndex)..<closing])
                if tag.lowercased().hasPrefix("offset:") {
                    let value = String(tag.dropFirst("offset:".count)).trimmingCharacters(in: .whitespaces)
                    if let offset = signedInteger(value) {
                        if hasOffset { diagnostics.append("第 \(lineIndex + 1) 行重复声明 offset，仅使用最后一个有效值。") }
                        offsetMilliseconds = offset
                        hasOffset = true
                    } else {
                        diagnostics.append("第 \(lineIndex + 1) 行的 offset 不是有效毫秒整数。")
                    }
                } else if let extracted = extractLRCTimestamp(tag) {
                    timestamps.append(extracted.timestamp)
                    if let trailing = extracted.trailing, !trailing.isEmpty {
                        let afterClosing = rest[rest.index(after: closing)...]
                        rest = Substring(trailing + (afterClosing.isEmpty ? "" : " " + afterClosing))
                        break
                    }
                } else {
                    if tag.contains(":"), tag.first?.isNumber == true || tag.hasPrefix("-") || tag.hasPrefix("+") {
                        diagnostics.append("第 \(lineIndex + 1) 行含无效时间戳：\(tag)。")
                    }
                    // 未识别的方括号是正文边界，不能吞掉角色、音效或序号说明。
                    break
                }
                rest = rest[rest.index(after: closing)...]
                while rest.first?.isWhitespace == true { rest.removeFirst() }
            }
            guard !timestamps.isEmpty else { continue }
            // 无正文的合法时间戳是前一句的结束边界，不是坏字幕。
            for timestamp in timestamps {
                cues.append((timestamp, String(rest), lineIndex + 1))
            }
        }

        // LRC 的正 offset 表示提前；与播放器的用户偏移分开，只在此处应用一次。
        let shifted = cues.compactMap { cue -> (start: Double, text: String, line: Int)? in
            let start = cue.start - offsetMilliseconds / 1000
            guard start.isFinite else {
                diagnostics.append("第 \(cue.line) 行应用 offset 后超出有效时间范围。")
                return nil
            }
            return (max(0, start), cue.text, cue.line)
        }.enumerated().sorted { lhs, rhs in
            lhs.element.start == rhs.element.start ? lhs.offset < rhs.offset : lhs.element.start < rhs.element.start
        }.map(\.element)

        var timed: [(start: Double, end: Double, text: String)] = []
        var nextDistinctStart: Double?
        for index in shifted.indices.reversed() {
            let cue = shifted[index]
            if index + 1 < shifted.count, shifted[index + 1].start > cue.start {
                nextDistinctStart = shifted[index + 1].start
            }
            guard !cue.text.isEmpty else { continue }
            let end = nextDistinctStart ?? cue.start + 5
            guard end.isFinite, end > cue.start else {
                diagnostics.append("第 \(cue.line) 行无法形成有效字幕时段。")
                continue
            }
            timed.append((cue.start, end, cue.text))
        }
        return document(content, cues: Array(timed.reversed()), diagnostics: diagnostics)
    }

    private struct Block {
        let firstLine: Int
        var lines: [String]
    }

    private static func parseTimedBlocks(_ content: String, isVTT: Bool) -> SubtitleDocument {
        var cues: [(start: Double, end: Double, text: String)] = []
        var diagnostics: [String] = []
        for block in blocks(in: content) {
            let first = block.lines[0]
            if isVTT, first == "NOTE" || first.hasPrefix("NOTE ") || first.hasPrefix("NOTE\t")
                || first == "STYLE" || first == "REGION" { continue }
            guard let timingIndex = block.lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let lineNumber = block.firstLine + timingIndex
            let parts = block.lines[timingIndex].components(separatedBy: "-->")
            guard parts.count == 2,
                  let start = parseTimestamp(parts[0].trimmingCharacters(in: .whitespaces), allowsLongMinutes: true),
                  let endToken = parts[1].split(whereSeparator: \.isWhitespace).first,
                  var end = parseTimestamp(String(endToken), allowsLongMinutes: true) else {
                diagnostics.append("第 \(lineNumber) 行时间范围无效，必须为非负有限值。")
                continue
            }
            if end <= start {
                // 保留可播放区间：跨分钟错位回补 60 秒，其余非正区间使用最短展示时长。
                if start - end >= 50 && start - end <= 65 {
                    end += 60.0
                    diagnostics.append(String(format: "第 %lld 行结束时间早于开始时间，已按跨分钟情况补回 60 秒。", lineNumber))
                } else {
                    end = start + 2.5
                    diagnostics.append(String(format: "第 %lld 行时间范围无效，已使用 2.5 秒显示时长。", lineNumber))
                }
            }
            let text = block.lines.dropFirst(timingIndex + 1).joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else {
                diagnostics.append("第 \(lineNumber) 行对应字幕为空，已跳过。")
                continue
            }
            cues.append((start, end, text))
        }
        return document(content, cues: cues, diagnostics: diagnostics)
    }

    private static func document(_ rawText: String,
                                 cues: [(start: Double, end: Double, text: String)],
                                 diagnostics: [String]) -> SubtitleDocument {
        let sorted = cues.enumerated().sorted { lhs, rhs in
            lhs.element.start == rhs.element.start ? lhs.offset < rhs.offset : lhs.element.start < rhs.element.start
        }.map(\.element)
        let entries = sorted.enumerated().map { index, cue in
            TimedSubtitle(id: index, index: index, start: cue.start, end: cue.end, text: cue.text)
        }
        return SubtitleDocument(entries: entries, rawText: rawText,
                                isSynchronized: !entries.isEmpty, diagnostics: diagnostics)
    }

    private static func normalizedText(_ content: String) -> String {
        let hasBOM = content.unicodeScalars.first == "\u{FEFF}"
        // `\r\n` 在 Swift 中属于单个扩展字素簇，`String.contains("\r")` 在 iOS 26 上会返回 false。
        let hasCR = content.utf8.contains(0x0D)
        if !hasBOM && !hasCR { return content }
        let text = hasBOM ? String(content.unicodeScalars.dropFirst()) : content
        guard hasCR else { return text }
        return text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    private static func blocks(in content: String) -> [Block] {
        var result: [Block] = []
        var current: Block?
        for (index, value) in normalizedText(content).components(separatedBy: "\n").enumerated() {
            let line = value.trimmingCharacters(in: .whitespaces)
            if line.isEmpty {
                if let block = current { result.append(block) }
                current = nil
            } else if current != nil {
                current?.lines.append(line)
            } else {
                current = Block(firstLine: index + 1, lines: [line])
            }
        }
        if let block = current { result.append(block) }
        return result
    }

    private static func parseTimestamp(_ value: String, allowsLongMinutes: Bool = false) -> Double? {
        let normalized = value.replacingOccurrences(of: ",", with: ".")
            .replacingOccurrences(of: "。", with: ".")
            .replacingOccurrences(of: "：", with: ":")
            .trimmingCharacters(in: .whitespaces)
        let parts = normalized.components(separatedBy: ":")
        guard parts.count == 2 || parts.count == 3,
              let minutes = unsignedInteger(parts[parts.count - 2]),
              let seconds = secondsValue(parts[parts.count - 1]),
              seconds < 65, allowsLongMinutes || minutes < 60 else { return nil }
        let hours: Double
        if parts.count == 3 {
            guard let value = unsignedInteger(parts[0]) else { return nil }
            hours = value
        } else {
            hours = 0
        }
        let result = hours * 3600 + minutes * 60 + seconds
        return result.isFinite && result >= 0 ? result : nil
    }

    private static func extractLRCTimestamp(_ tag: String) -> (timestamp: Double, trailing: String?)? {
        let trimmed = tag.trimmingCharacters(in: .whitespaces)
        if let ts = parseLRCTimestamp(trimmed) {
            return (ts, nil)
        }
        // 允许时间戳后无空格直接跟随歌词文本。
        let validChars = CharacterSet(charactersIn: "0123456789:.-+。：")
        if let nonTsIndex = trimmed.unicodeScalars.firstIndex(where: { !validChars.contains($0) }) {
            let stringIndex = String.Index(nonTsIndex, within: trimmed) ?? trimmed.endIndex
            let candidateTag = String(trimmed[..<stringIndex]).trimmingCharacters(in: .whitespaces)
            let trailing = String(trimmed[stringIndex...]).trimmingCharacters(in: .whitespaces)
            if let ts = parseLRCTimestamp(candidateTag), !trailing.isEmpty {
                return (ts, trailing)
            }
        } else if let spaceIndex = trimmed.firstIndex(where: { $0.isWhitespace }) {
            let candidateTag = String(trimmed[..<spaceIndex])
            let trailing = String(trimmed[spaceIndex...]).trimmingCharacters(in: .whitespaces)
            if let ts = parseLRCTimestamp(candidateTag), !trailing.isEmpty {
                return (ts, trailing)
            }
        }
        return nil
    }

    private static func parseLRCTimestamp(_ tag: String) -> Double? {
        var normalized = tag.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: "。", with: ".")
            .replacingOccurrences(of: "：", with: ":")
        if normalized.hasSuffix(".") { normalized.removeLast() }
        let parts = normalized.components(separatedBy: ":")
        guard parts.count == 2 || parts.count == 3 else { return nil }
        // 末段含小数点才是小时制，避免把既有 MM:SS:小数格式误读为小时。
        if parts.count == 3, parts[2].contains(".") {
            guard (1...2).contains(parts[1].count) else { return nil }
            return parseTimestamp(normalized, allowsLongMinutes: true)
        }
        let value = parts.count == 3 ? "\(parts[0]):\(parts[1]).\(parts[2])" : normalized
        return parseTimestamp(value, allowsLongMinutes: true)
    }

    private static func secondsValue(_ value: String) -> Double? {
        var clean = value.replacingOccurrences(of: "。", with: ".").trimmingCharacters(in: .whitespaces)
        if clean.hasSuffix(".") { clean.removeLast() }
        let parts = clean.components(separatedBy: ".")
        guard parts.count <= 2,
              (1...2).contains(parts[0].count),
              unsignedInteger(parts[0]) != nil else { return nil }
        if parts.count == 2 {
            let fraction = parts[1]
            // 将异常负毫秒归一化为零，避免把它解释成负时间。
            if fraction == "-1" || fraction == "-01" || fraction.hasPrefix("-") {
                clean = parts[0] + ".00"
            } else {
                guard unsignedInteger(fraction) != nil else { return nil }
            }
        }
        guard let result = Double(clean), result.isFinite else { return nil }
        return result
    }

    private static func unsignedInteger(_ value: String) -> Double? {
        guard !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }),
              let result = Double(value), result.isFinite else { return nil }
        return result
    }

    private static func signedInteger(_ value: String) -> Double? {
        let digits = value.hasPrefix("+") || value.hasPrefix("-") ? String(value.dropFirst()) : value
        guard unsignedInteger(digits) != nil, let result = Double(value), result.isFinite else { return nil }
        return result
    }
}
