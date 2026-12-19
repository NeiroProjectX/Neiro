import Foundation

/// Wraps the work list and pagination metadata returned by list and search endpoints.
struct WorksResponse: Codable, Equatable, Sendable {
    let works: [Work]
    let pagination: Pagination

    enum CodingKeys: String, CodingKey {
        case works, pagination
    }
}

/// Pagination metadata returned by the API.
struct Pagination: Codable, Equatable, Sendable {
    let currentPage: Int
    let pageSize: Int
    let totalCount: Int

    enum CodingKeys: String, CodingKey {
        case currentPage = "currentPage"
        case pageSize = "pageSize"
        case totalCount = "totalCount"
    }

    init(currentPage: Int, pageSize: Int, totalCount: Int) {
        self.currentPage = currentPage
        self.pageSize = pageSize
        self.totalCount = totalCount
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        currentPage = try c.decode(Int.self, forKey: .currentPage)
        pageSize = try c.decode(Int.self, forKey: .pageSize)
        totalCount = try c.decode(Int.self, forKey: .totalCount)
        try APINumericBounds.validatePagination(page: currentPage, size: pageSize,
                                                count: totalCount, path: decoder.codingPath)
    }

    static func pageCount(totalCount: Int, pageSize: Int) -> Int {
        guard totalCount > 0, pageSize > 0 else { return 1 }
        return 1 + (totalCount - 1) / pageSize
    }

    var totalPages: Int { Self.pageCount(totalCount: totalCount, pageSize: pageSize) }

    var hasNextPage: Bool {
        currentPage > 0 && currentPage < totalPages
    }
}

/// Wraps reviews and pagination metadata returned for a work.
struct ReviewResponse: Codable {
    let reviews: [WorkReview]
    let pagination: Pagination
}

/// Represents a review or a user's progress marker for a work.
struct WorkReview: Codable, Identifiable, Equatable {
    let id: Int
    let userId: Int
    let workId: Int
    /// 评论者用户名。
    let name: String
    /// 用户对作品的进度标记（marked/listening/listened/replay/postponed）。
    let progress: String?
    let rating: Int?
    let reviewText: String?
    let createdAt: String?
    let updatedAt: String?

    enum CodingKeys: String, CodingKey {
        case id
        case userId = "user_id"
        case workId = "work_id"
        case name, progress, rating
        case reviewText = "review_text"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }
}
