import Foundation

/// 仅在显示层去除已知音频和字幕扩展名，原始标题仍用于匹配与持久化。
/// 连续处理复合后缀，保留未知后缀；结果为空或仅空白时返回原值。
enum TrackTitleFormatter {
    /// 已知音频/字幕扩展名（小写）。新增扩展名在此维护，保持显示层单一来源。
    private static let knownExtensions: Set<String> = [
        "mp3", "m4a", "flac", "wav", "aac", "ogg", "opus", "wma",
        "m3u8",
        "vtt", "srt", "lrc",
    ]

    static func displayTitle(from raw: String) -> String {
        var current = raw
        while let dotIndex = current.lastIndex(of: ".") {
            let extStart = current.index(after: dotIndex)
            guard extStart < current.endIndex else { break }
            let ext = String(current[extStart...]).lowercased()
            guard knownExtensions.contains(ext) else { break }
            current = String(current[..<dotIndex])
        }
        if current.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return raw
        }
        return current
    }
}
