import Foundation
import CoreFoundation

enum SubtitleTextEncoding: String, Codable, CaseIterable, Hashable, Sendable {
    case automatic
    case utf8
    case utf16LittleEndian
    case utf16BigEndian
    case gb18030
    case shiftJIS

    var displayName: String {
        switch self {
        case .automatic: return "自动（BOM / UTF-8）"
        case .utf8: return "UTF-8"
        case .utf16LittleEndian: return "UTF-16 LE"
        case .utf16BigEndian: return "UTF-16 BE"
        case .gb18030: return "GB18030"
        case .shiftJIS: return "Shift-JIS"
        }
    }

    var shortDisplayName: String {
        switch self {
        case .automatic: return "自动"
        case .utf8: return "UTF-8"
        case .utf16LittleEndian: return "UTF-16 LE"
        case .utf16BigEndian: return "UTF-16 BE"
        case .gb18030: return "GB18030"
        case .shiftJIS: return "Shift-JIS"
        }
    }

    fileprivate var stringEncoding: String.Encoding {
        switch self {
        case .automatic, .utf8: return .utf8
        case .utf16LittleEndian: return .utf16LittleEndian
        case .utf16BigEndian: return .utf16BigEndian
        case .shiftJIS: return .shiftJIS
        case .gb18030:
            return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        }
    }
}

enum SubtitleTextDecodingError: Error, LocalizedError, Equatable, Sendable {
    case encodingRequired
    case invalidEncoding(SubtitleTextEncoding)
    case invalidByteOrderMark
    case emptyContent

    var errorDescription: String? {
        switch self {
        case .encodingRequired:
            return "字幕不是有效 UTF-8 且没有 BOM，请手动选择 GB18030、Shift-JIS 或 UTF-16 编码。"
        case .invalidEncoding(let encoding):
            return "无法按 \(encoding.displayName) 完整解码字幕，请检查文件或重新选择编码。"
        case .invalidByteOrderMark:
            return "字幕 BOM 与文件内容不匹配，无法完整解码。"
        case .emptyContent:
            return "字幕内容为空。"
        }
    }
}

/// 播放、导入和文件查看共用此入口，不根据“能读出字符串”猜测旧编码。
enum SubtitleTextDecoder {
    static func decodeWithEncoding(_ data: Data, encoding: SubtitleTextEncoding = .automatic) throws -> (text: String, effectiveEncoding: SubtitleTextEncoding) {
        if let mark = byteOrderMarks.first(where: { data.starts(with: $0.bytes) }) {
            guard let text = strictDecode(Data(data.dropFirst(mark.bytes.count)), encoding: mark.encoding) else {
                throw SubtitleTextDecodingError.invalidByteOrderMark
            }
            let effective: SubtitleTextEncoding = {
                switch mark.encoding {
                case .utf8: return .utf8
                case .utf16LittleEndian: return .utf16LittleEndian
                case .utf16BigEndian: return .utf16BigEndian
                default: return .automatic
                }
            }()
            return (text, effective)
        }
        if encoding != .automatic {
            guard let text = strictDecode(data, encoding: encoding.stringEncoding) else {
                throw SubtitleTextDecodingError.invalidEncoding(encoding)
            }
            return (text, encoding)
        }
        if let text = strictDecode(data, encoding: .utf8) {
            return (text, .utf8)
        }

        // UTF-8 失败后尝试受支持的本地编码，并按字幕特征评分选择结果。
        let candidates: [SubtitleTextEncoding] = [.gb18030, .shiftJIS, .utf16LittleEndian]
        var best: (text: String, encoding: SubtitleTextEncoding, score: Int)?
        for candidate in candidates {
            if let text = strictDecode(data, encoding: candidate.stringEncoding) {
                let score = textPlausibilityScore(text)
                if score > 0 && (best == nil || score > best!.score) {
                    best = (text, candidate, score)
                }
            }
        }
        if let best = best {
            return (best.text, best.encoding)
        }

        throw SubtitleTextDecodingError.encodingRequired
    }

    static func decode(_ data: Data, encoding: SubtitleTextEncoding = .automatic) throws -> String {
        try decodeWithEncoding(data, encoding: encoding).text
    }

    static func document(from data: Data, encoding: SubtitleTextEncoding = .automatic,
                         fileExtension: String? = nil) throws -> SubtitleDocument {
        let (text, detected) = try decodeWithEncoding(data, encoding: encoding)
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SubtitleTextDecodingError.emptyContent
        }
        var doc = SubtitleParser.parse(text, fileExtension: fileExtension)
        doc.detectedEncoding = detected
        return doc
    }

    private struct ByteOrderMark {
        let bytes: [UInt8]
        let encoding: String.Encoding
    }

    // UTF-32 LE 必须先于 UTF-16 LE 检查，二者共享前两个字节。
    private static let byteOrderMarks: [ByteOrderMark] = [
        ByteOrderMark(bytes: [0xFF, 0xFE, 0x00, 0x00], encoding: .utf32LittleEndian),
        ByteOrderMark(bytes: [0x00, 0x00, 0xFE, 0xFF], encoding: .utf32BigEndian),
        ByteOrderMark(bytes: [0xEF, 0xBB, 0xBF], encoding: .utf8),
        ByteOrderMark(bytes: [0xFF, 0xFE], encoding: .utf16LittleEndian),
        ByteOrderMark(bytes: [0xFE, 0xFF], encoding: .utf16BigEndian)
    ]

    private static func textPlausibilityScore(_ text: String) -> Int {
        // 仅对含 LRC/VTT 时间标记的文本评分，避免将任意短二进制误判为字幕。
        guard (text.contains("[") && text.contains("]")) || text.contains("-->") else { return 0 }
        var score = 0
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (48...57).contains(v) || v == 91 || v == 93 || v == 58 || v == 46 {
                score += 2
            } else if (0x4E00...0x9FFF).contains(v) {
                score += 5
            } else if (0x3040...0x30FF).contains(v) {
                score += 6
            } else if [0xFF0C, 0x3002, 0xFF01, 0xFF1F, 0x300C, 0x300D, 0x3010, 0x3011].contains(v) {
                score += 4
            } else if (0x01...0x1F).contains(v) && v != 10 && v != 13 && v != 9 {
                score -= 20
            }
        }
        return score >= 15 ? score : 0
    }

    /// 确认字符串可完整解码；不以重新编码后的字节相等作为判据，
    /// 因 GB18030 和 Shift-JIS 存在合法的非一一映射字符。
    private static func strictDecode(_ data: Data, encoding: String.Encoding) -> String? {
        guard let text = String(data: data, encoding: encoding) else { return nil }
        // 先做 O(bytes) UTF-8 NUL 扫描，仅确含 NUL 时才做字符级剔除与统计。
        let nullCount = text.utf8.contains(0) ? text.utf8.reduce(into: 0) { if $1 == 0 { $0 += 1 } } : 0
        guard nullCount == 0 || (nullCount <= 8 && Double(nullCount) / Double(max(1, text.count)) < 0.01) else {
            return nil
        }
        let cleaned = nullCount > 0 ? text.replacingOccurrences(of: "\0", with: "") : text
        if encoding != .utf8, cleaned.unicodeScalars.contains(where: { $0.value == 0xFFFD }) {
            return nil
        }
        return cleaned
    }
}
