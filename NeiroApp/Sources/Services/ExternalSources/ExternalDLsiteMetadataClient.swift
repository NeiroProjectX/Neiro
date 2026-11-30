import Foundation

/// 商品资料按完整 RJ 批量获取；只丰富展示字段，不接管外源作品或播放身份。
actor ExternalDLsiteMetadataClient {
    private static let cacheCapacity = 128
    private let session: URLSession
    private var cached: [String: CachedProduct] = [:]
    private var insertionOrder: [String] = []
    private var pending: [String: PendingProducts] = [:]
    private var revision = 0

    private struct PendingProducts {
        let id = UUID()
        let task: Task<[String: ExternalDLsiteProduct], Error>
    }

    private enum CachedProduct {
        case available(ExternalDLsiteProduct)
        case unavailable

        var product: ExternalDLsiteProduct? {
            if case .available(let product) = self { return product }
            return nil
        }
    }

    init(session: URLSession) { self.session = session }

    func products(for keys: [String]) async throws -> [String: ExternalDLsiteProduct] {
        try Task.checkCancellation()
        guard keys.count <= 100 else { throw ExternalSourceError.invalidResponse }
        for key in keys {
            guard ExternalRJPattern.normalized(key) == key, Int(key.dropFirst(2)) != nil else {
                throw ExternalSourceError.invalidResponse
            }
        }
        let requested = Set(keys)
        var result = requested.reduce(into: [String: ExternalDLsiteProduct]()) { result, key in
            if let product = cached[key]?.product { result[key] = product }
        }
        let missing = requested.filter { cached[$0] == nil }.sorted()
        if !missing.isEmpty {
            let generation = revision
            let batchKey = missing.joined(separator: ",")
            let request: PendingProducts
            if let existing = pending[batchKey] {
                request = existing
            } else {
                request = PendingProducts(task: Task { try await self.requestProducts(missing) })
                pending[batchKey] = request
            }
            do {
                let products = try await request.task.value
                try Task.checkCancellation()
                guard generation == revision else { throw CancellationError() }
                result.merge(products) { _, current in current }
                if pending[batchKey]?.id == request.id { pending[batchKey] = nil }
                for key in missing {
                    if cached[key] == nil { insertionOrder.append(key) }
                    cached[key] = products[key].map(CachedProduct.available) ?? .unavailable
                }
                while insertionOrder.count > Self.cacheCapacity {
                    cached[insertionOrder.removeFirst()] = nil
                }
            } catch {
                if pending[batchKey]?.id == request.id { pending[batchKey] = nil }
                throw error
            }
        }
        return result
    }

    func invalidateCache() {
        revision &+= 1
        pending.values.forEach { $0.task.cancel() }
        pending.removeAll()
        cached.removeAll()
        insertionOrder.removeAll()
    }

    private func requestProducts(_ keys: [String]) async throws -> [String: ExternalDLsiteProduct] {
        var components = URLComponents(string: "https://www.dlsite.com/maniax/product/info/ajax")!
        components.queryItems = [URLQueryItem(name: "product_id", value: keys.joined(separator: ","))]
        guard let url = components.url else { throw ExternalSourceError.invalidResponse }
        var request = try ExternalSourceRequestFactory.makeGET(url, accept: "application/json")
        request.setValue("ja-JP", forHTTPHeaderField: "Accept-Language")
        let (bytes, response) = try await AppNetworkSessions.shared.current(session).bytes(for: request)
        try ExternalHTTPValidator.validate(response, expectedContentTypePrefix: "application/json")
        guard response.expectedContentLength <= Int64(ExternalHTTPValidator.maximumBodyBytes) else {
            throw ExternalSourceError.invalidResponse
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < ExternalHTTPValidator.maximumBodyBytes else {
                throw ExternalSourceError.invalidResponse
            }
            data.append(byte)
        }
        try Task.checkCancellation()
        let envelope = try JSONDecoder().decode(ProductEnvelope.self, from: data)
        guard Set(envelope.products.keys).isSubset(of: Set(keys)) else {
            throw ExternalSourceError.malformedResponse(endpoint: "DLsite product/info", field: "product_id")
        }
        for product in envelope.products.values { try product.validate() }
        return envelope.products
    }

    private struct ProductEnvelope: Decodable {
        let products: [String: ExternalDLsiteProduct]

        init(from decoder: Decoder) throws {
            // 官方端点在全部番号不存在时返回 []，有命中时返回按 RJ 分组的对象。
            if let empty = try? decoder.unkeyedContainer() {
                guard empty.isAtEnd else {
                    throw ExternalSourceError.malformedResponse(endpoint: "DLsite product/info", field: "product_id")
                }
                products = [:]
            } else {
                products = try decoder.singleValueContainer().decode([String: ExternalDLsiteProduct].self)
            }
        }
    }
}

struct ExternalDLsiteProduct: Decodable, Sendable {
    let name: String?
    let price: Int?
    let officialPrice: Int?
    let isSale: Bool?
    let discountRate: Int?
    let dlCount: Int?
    let rateAverage: Double?
    let rateAverage2dp: Double?
    let rateCount: Int?
    let registDate: String?

    enum CodingKeys: String, CodingKey {
        case name = "work_name"
        case price
        case officialPrice = "official_price"
        case isSale = "is_sale"
        case discountRate = "discount_rate"
        case dlCount = "dl_count"
        case rateAverage = "rate_average"
        case rateAverage2dp = "rate_average_2dp"
        case rateCount = "rate_count"
        case registDate = "regist_date"
    }

    func validate() throws {
        let counts = [price, officialPrice, dlCount, rateCount].compactMap { $0 }
        let ratings = [rateAverage, rateAverage2dp].compactMap { $0 }
        guard counts.allSatisfy({ $0 >= 0 }), ratings.allSatisfy({ $0.isFinite && (0...5).contains($0) }),
              discountRate.map({ (0...100).contains($0) }) ?? true,
              name.map({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) ?? true else {
            throw ExternalSourceError.malformedResponse(endpoint: "DLsite product/info", field: "product metadata")
        }
    }
}
