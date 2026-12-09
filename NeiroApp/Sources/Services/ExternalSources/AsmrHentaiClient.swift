import Foundation

/// 只调用公开浏览、检索和详情接口；语言固定为源站日文版。
actor AsmrHentaiClient {
    static let apiURL = URL(string: "https://newapi.asmrhentai.net")!
    static let mediaHeaders = [
        "Referer": "https://asmrhentai.net/",
        "Origin": "https://asmrhentai.net"
    ]
    static let browsePageSize = 24
    static let searchPageSize = 42
    private static let cacheCapacity = 32

    private let session: URLSession
    private var infos: [String: AsmrHentaiInfo] = [:]
    private var pending: [String: Task<AsmrHentaiInfo, Error>] = [:]
    private var insertionOrder: [String] = []
    private var revision = 0

    init(session: URLSession) { self.session = session }

    func browse(page: Int, sort: AsmrHentaiDiscoverSort = .latestUpload) async throws -> AsmrHentaiDiscoverPage {
        try await request("Discover", body: DiscoverRequest(b: page - 1, c: sort.rawValue))
    }

    func search(keyword: String, page: Int) async throws -> AsmrHentaiSearchPage {
        try await request("Search", body: SearchRequest(b: keyword, e: page - 1))
    }

    /// 详情与文件树并行进入时共享同一个请求；刷新后旧请求不得重新填充缓存。
    func info(for key: String) async throws -> AsmrHentaiInfo {
        try Self.validateWorkKey(key)
        if let cached = infos[key] { return cached }
        let generation = revision
        let task: Task<AsmrHentaiInfo, Error>
        if let existing = pending[key] {
            task = existing
        } else {
            task = Task { try await self.requestInfo(key) }
            pending[key] = task
        }
        do {
            let info = try await task.value
            try Task.checkCancellation()
            guard generation == revision else { throw CancellationError() }
            pending[key] = nil
            if infos.updateValue(info, forKey: key) == nil {
                insertionOrder.append(key)
                if insertionOrder.count > Self.cacheCapacity {
                    infos[insertionOrder.removeFirst()] = nil
                }
            }
            return info
        } catch {
            if generation == revision { pending[key] = nil }
            throw error
        }
    }

    func invalidateCache() {
        revision &+= 1
        pending.values.forEach { $0.cancel() }
        pending.removeAll()
        infos.removeAll()
        insertionOrder.removeAll()
    }

    static func validateWorkKey(_ key: String) throws {
        guard let normalized = ExternalRJPattern.normalized(key), normalized == key,
              key.utf8.dropFirst(2).allSatisfy({ (48...57).contains($0) }) else {
            throw ExternalSourceError.invalidResponse
        }
    }

    static func validateTrackKey(_ key: String) throws {
        guard !key.isEmpty, key.utf8.count <= 128,
              key.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0)
                  || (97...122).contains($0) || $0 == 45 || $0 == 95 }) else {
            throw ExternalSourceError.invalidResponse
        }
    }

    private func requestInfo(_ key: String) async throws -> AsmrHentaiInfo {
        let info: AsmrHentaiInfo = try await request("Info", body: InfoRequest(b: key))
        guard info.key == key, !info.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ExternalSourceError.malformedResponse(endpoint: "Info", field: "a/b")
        }
        if let date = info.publishedAt, !date.isFinite || date < 0 || date > 253_402_300_799 {
            throw ExternalSourceError.malformedResponse(endpoint: "Info", field: "e")
        }
        return info
    }

    private func request<Response: Decodable & Sendable, Body: Encodable>(
        _ endpoint: String, body: Body
    ) async throws -> Response {
        let url = Self.apiURL.appendingPathComponent("Core").appendingPathComponent(endpoint)
        var request = try ExternalSourceRequestFactory.makePOST(
            url, body: AsmrHentaiCodec.encode(body))
        request.setValue("f/s", forHTTPHeaderField: "Content-Type")
        request.setValue("", forHTTPHeaderField: "Accept-Language")
        for (name, value) in Self.mediaHeaders { request.setValue(value, forHTTPHeaderField: name) }

        let (bytes, response) = try await AppNetworkSessions.shared.current(session).bytes(for: request)
        let status = ExternalHTTPValidator.statusCode(response)
        let isInfoConflict = endpoint == "Info" && status == 409
        guard status == 200 || isInfoConflict else {
            try ExternalHTTPValidator.validate(response)
            throw ExternalSourceError.invalidResponse
        }
        // 真实二进制响应同时使用 f/s、z/r；有效载荷由有界 Codec/DTO 验证。
        if let contentType = ExternalHTTPValidator.header(response, name: "Content-Type")?.lowercased(),
           contentType.hasPrefix("text/html") || contentType.hasPrefix("application/xhtml+xml") {
            throw ExternalSourceError.invalidResponse
        }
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
        if isInfoConflict {
            // 本站用这个固定正文表达作品不存在；其他 409 仍保留为可重试错误。
            if String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) == "Asmr doesn't exist" {
                throw ExternalSourceError.workNotFound
            }
            try ExternalHTTPValidator.validate(response)
            throw ExternalSourceError.invalidResponse
        }
        do {
            return try AsmrHentaiCodec.decode(Response.self, from: data)
        } catch let error as DecodingError {
            let path: [CodingKey]
            switch error {
            case .keyNotFound(let key, let context): path = context.codingPath + [key]
            case .typeMismatch(_, let context), .valueNotFound(_, let context), .dataCorrupted(let context):
                path = context.codingPath
            @unknown default: path = []
            }
            throw ExternalSourceError.malformedResponse(
                endpoint: endpoint, field: path.isEmpty ? "JSON" : path.map(\.stringValue).joined(separator: "."))
        }
    }

    private struct DiscoverRequest: Encodable {
        let a = "ja"
        let b: Int
        let c: Int
        let d: [String] = []
    }

    private struct SearchRequest: Encodable {
        let a = "ja"
        let b: String
        let c = ""
        let d: [String] = []
        let e: Int
    }

    private struct InfoRequest: Encodable {
        let a = "ja"
        let b: String
    }
}

struct AsmrHentaiSummary: Decodable, Sendable {
    let key: String
    let title: String
    let circle: String?
    enum CodingKeys: String, CodingKey { case key = "a", title = "b", circle = "c" }
}

struct AsmrHentaiDiscoverPage: Decodable, Sendable {
    let works: [AsmrHentaiSummary]
    let totalPages: Int
    enum CodingKeys: String, CodingKey { case works = "b", totalPages = "c" }
}

struct AsmrHentaiSearchPage: Decodable, Sendable {
    let works: [AsmrHentaiSummary]
    let totalPages: Int
    enum CodingKeys: String, CodingKey { case works = "a", totalPages = "b" }
}

enum AsmrHentaiDiscoverSort: Int, Sendable {
    /// 站点主页：`最新上传`
    case latestUpload = 0
    /// 站点 `/release/`：`最新发布`
    case latestRelease = 1
}

struct AsmrHentaiInfo: Decodable, Sendable {
    let key: String
    let title: String
    let circle: String?
    let ageRating: String?
    let publishedAt: Double?
    let genres: [String]
    let directories: [Directory]
    enum CodingKeys: String, CodingKey {
        case key = "a", title = "b", circle = "c", ageRating = "d", publishedAt = "e", genres = "f", directories = "h"
    }

    struct Directory: Decodable, Sendable {
        let title: String
        let tracks: [Audio]
        let children: [Directory]?
        enum CodingKeys: String, CodingKey { case title = "a", tracks = "b", children = "c" }
    }

    struct Audio: Decodable, Sendable {
        let key: String
        let title: String
        let duration: Double
        enum CodingKeys: String, CodingKey { case key = "a", title = "b", duration = "c" }
    }
}
