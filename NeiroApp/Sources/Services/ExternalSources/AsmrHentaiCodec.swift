import Foundation

/// 源站公开 f/s 协议：UTF-8 JSON 的每个字节取反后倒序。
enum AsmrHentaiCodec {
    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let json = try JSONEncoder().encode(value)
        try ExternalHTTPValidator.validateBodySize(json)
        return Data(json.reversed().map { ~$0 })
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try ExternalHTTPValidator.validateBodySize(data)
        let json = Data(data.reversed().map { ~$0 })
        guard String(data: json, encoding: .utf8) != nil else {
            throw ExternalSourceError.invalidResponse
        }
        return try JSONDecoder().decode(type, from: json)
    }
}
