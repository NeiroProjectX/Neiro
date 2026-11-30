import Foundation

/// 网络数值在进入时间、评分和分页运算前验证；非法输入显式成为解码错误。
enum APINumericBounds {
    static let maximumSeconds = Double(Int.max).nextDown

    static func optionalNumber<Key: CodingKey>(
        in container: KeyedDecodingContainer<Key>, forKey key: Key,
        range: ClosedRange<Double> = 0...maximumSeconds
    ) throws -> Double? {
        guard let value = try container.decodeIfPresent(Double.self, forKey: key) else { return nil }
        guard value.isFinite, range.contains(value) else {
            throw DecodingError.dataCorruptedError(forKey: key, in: container,
                                                  debugDescription: "Numeric value outside supported range")
        }
        return value
    }

    static func validatePagination(page: Int, size: Int, count: Int, path: [CodingKey]) throws {
        guard page > 0, size > 0, count >= 0 else {
            throw DecodingError.dataCorrupted(.init(codingPath: path,
                debugDescription: "Pagination requires positive page/pageSize and nonnegative totalCount"))
        }
    }
}
