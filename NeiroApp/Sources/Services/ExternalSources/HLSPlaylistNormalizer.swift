import Foundation

/// 修正源站把 IRI 原文直接写进 HLS 清单造成的 HTTP 400；文件名只按原始 UTF-8 转义。
enum HLSPlaylistNormalizer {
    /// 每个原始字节最多展开为三个 ASCII 字节；较长相对基址也受此总量约束。
    static let maximumNormalizedBytes = ExternalHTTPValidator.maximumBodyBytes * 3

    /// 只快照已结束的媒体清单。主清单和直播仍由 AVPlayer 处理，避免冻结动态清单。
    /// nil 表示无需这项适配；解析或资源地址错误会显式抛出。
    static func normalizedVODPlaylist(_ data: Data, baseURL: URL) throws -> Data? {
        let text = try ExternalHTTPValidator.decodeText(data)
        let lines = text.components(separatedBy: "\n").map {
            $0.hasSuffix("\r") ? String($0.dropLast()) : $0
        }
        guard lines.first == "#EXTM3U" else { throw ExternalSourceError.invalidResponse }
        guard lines.contains("#EXT-X-ENDLIST"),
              lines.contains(where: { $0.hasPrefix("#EXTINF:") }),
              !lines.contains(where: { $0.hasPrefix("#EXT-X-STREAM-INF:") }) else { return nil }

        let attributePattern = try NSRegularExpression(pattern: #"[:,]URI="([^"]*)""#)
        let addresses = lines.flatMap { line -> [String] in
            guard !line.isEmpty else { return [] }
            if !line.hasPrefix("#") { return [line] }
            guard line.hasPrefix("#EXT-X-") else { return [] }
            return attributePattern.matches(in: line, range: NSRange(line.startIndex..., in: line))
                .compactMap { Range($0.range(at: 1), in: line).map { String(line[$0]) } }
        }
        guard addresses.contains(where: { !percentEncodedURI($0).utf8.elementsEqual($0.utf8) }) else {
            return nil
        }
        var result = Data()
        for (index, line) in lines.enumerated() {
            let normalized = try normalize(line, baseURL: baseURL, attributePattern: attributePattern)
            let byteCount = normalized.utf8.count + (index > 0 ? 1 : 0)
            guard byteCount <= maximumNormalizedBytes - result.count else {
                throw ExternalSourceError.invalidResponse
            }
            if index > 0 { result.append(0x0A) }
            result.append(contentsOf: normalized.utf8)
        }
        return result
    }

    private static func normalize(_ line: String, baseURL: URL,
                                  attributePattern: NSRegularExpression) throws -> String {
        guard !line.isEmpty else { return line }
        if !line.hasPrefix("#") { return try resolve(line, baseURL: baseURL) }
        guard line.hasPrefix("#EXT-X-") else { return line }
        var rewritten = line
        let matches = attributePattern.matches(in: line, range: NSRange(line.startIndex..., in: line))
        for match in matches.reversed() {
            guard let sourceRange = Range(match.range(at: 1), in: line),
                  let targetRange = Range(match.range(at: 1), in: rewritten) else {
                throw ExternalSourceError.invalidResponse
            }
            let address = try resolve(String(line[sourceRange]), baseURL: baseURL)
            rewritten.replaceSubrange(targetRange, with: address)
        }
        return rewritten
    }

    private static func resolve(_ raw: String, baseURL: URL) throws -> String {
        let encoded = percentEncodedURI(raw)
        guard !raw.isEmpty, let url = URL(string: encoded, relativeTo: baseURL)?.absoluteURL,
              url.scheme?.lowercased() == "https", url.host?.isEmpty == false,
              url.user == nil, url.password == nil else { throw ExternalSourceError.unsupportedMedia }
        return url.absoluteString
    }

    /// 不先解码或 NFC 化：已有 %XX 签名、字面百分号以及 NFC/NFD 文件键必须保持可区分。
    static func percentEncodedURI(_ raw: String) -> String {
        let bytes = Array(raw.utf8)
        let hex = Array("0123456789ABCDEF".utf8)
        let punctuation = Array("-._~:/?#@!$&'()*+,;=".utf8)
        let authorityEnd: Int
        if let colon = bytes.firstIndex(of: 0x3A),
           bytes.prefix(colon).allSatisfy({ (0x41...0x5A).contains($0) || (0x61...0x7A).contains($0) }),
           bytes.dropFirst(colon + 1).starts(with: [0x2F, 0x2F]) {
            authorityEnd = bytes.indices.dropFirst(colon + 3)
                .first(where: { [0x2F, 0x3F, 0x23].contains(bytes[$0]) }) ?? bytes.count
        } else if bytes.starts(with: [0x2F, 0x2F]) {
            authorityEnd = bytes.indices.dropFirst(2)
                .first(where: { [0x2F, 0x3F, 0x23].contains(bytes[$0]) }) ?? bytes.count
        } else {
            authorityEnd = 0
        }
        var result: [UInt8] = []
        result.reserveCapacity(bytes.count)
        for (index, byte) in bytes.enumerated() {
            let alphanumeric = (0x30...0x39).contains(byte) || (0x41...0x5A).contains(byte)
                || (0x61...0x7A).contains(byte)
            let escape = byte == 0x25 && index + 2 < bytes.count
                && isHex(bytes[index + 1]) && isHex(bytes[index + 2])
            let hostBracket = index < authorityEnd && (byte == 0x5B || byte == 0x5D)
            if alphanumeric || punctuation.contains(byte) || escape || hostBracket {
                result.append(byte)
            } else {
                result.append(contentsOf: [0x25, hex[Int(byte >> 4)], hex[Int(byte & 0x0F)]])
            }
        }
        return String(decoding: result, as: UTF8.self)
    }

    private static func isHex(_ byte: UInt8) -> Bool {
        (0x30...0x39).contains(byte) || (0x41...0x46).contains(byte) || (0x61...0x66).contains(byte)
    }
}
