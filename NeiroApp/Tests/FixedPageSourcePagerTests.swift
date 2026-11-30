import XCTest
@testable import Neiro

@MainActor
final class FixedPageSourcePagerTests: XCTestCase {
    func testFixedSourcePagesBecomeContinuousTwentyItemPages() async throws {
        for sourceSize in [14, 24, 42] {
            let total = sourceSize * 3 + 5
            let source = FixedPageFixture(total: total, pageSize: sourceSize)
            let pager = FixedPageSourcePager<Int>()
            var items: [Int] = []
            for number in 1...Pagination.pageCount(totalCount: total, pageSize: 20) {
                let result = try await pager.page(key: "browse", page: number, pageSize: 20,
                                                 sourcePageSize: sourceSize) { try await source.load($0) }
                XCTAssertEqual(result.page, number)
                XCTAssertEqual(result.pageSize, 20)
                XCTAssertEqual(result.totalCount, total)
                XCTAssertTrue(result.pagination.allowsPageSizeSelection)
                items += result.items
            }
            XCTAssertEqual(items, Array(0..<total), "固定页长 \(sourceSize) 不能漏项或重复")
            let requests = await source.requests
            XCTAssertEqual(requests.count, 4, "相交源页与末页都只读取一次")
        }
    }

    func testLargeCatalogOnlyLoadsIntersectingPagesAndRemembersTerminalCount() async throws {
        let source = FixedPageFixture(total: 100_003, pageSize: 14)
        let pager = FixedPageSourcePager<Int>()
        let first = try await pager.page(key: "browse", page: 1, pageSize: 20, sourcePageSize: 14) {
            try await source.load($0)
        }
        XCTAssertEqual(first.items, Array(0..<20))
        let firstRequests = await source.requests
        XCTAssertEqual(Set(firstRequests), [1, 2, 7144])
        let second = try await pager.page(key: "browse", page: 2, pageSize: 20, sourcePageSize: 14) {
            try await source.load($0)
        }
        XCTAssertEqual(second.items, Array(20..<40))
        let resized = try await pager.page(key: "browse", page: 1, pageSize: 30, sourcePageSize: 14) {
            try await source.load($0)
        }
        XCTAssertEqual(resized.items, Array(0..<30))
        XCTAssertEqual(resized.totalPages, 3334)
        let requests = await source.requests
        XCTAssertEqual(requests.count, 4, "翻页或改页长不能重新抓末页或全目录")
        XCTAssertEqual(requests.filter { $0 == 7144 }.count, 1)
    }

    func testQueriesAndExplicitRefreshDoNotReuseForeignOrOldPages() async throws {
        let first = FixedPageFixture(total: 17, pageSize: 14)
        let second = FixedPageFixture(total: 31, pageSize: 14)
        let pager = FixedPageSourcePager<Int>()
        _ = try await pager.page(key: "first", page: 1, pageSize: 20, sourcePageSize: 14) {
            try await first.load($0)
        }
        let result = try await pager.page(key: "second", page: 1, pageSize: 20, sourcePageSize: 14) {
            try await second.load($0)
        }
        XCTAssertEqual(result.totalCount, 31)
        await pager.invalidate()
        _ = try await pager.page(key: "first", page: 1, pageSize: 20, sourcePageSize: 14) {
            try await first.load($0)
        }
        let requests = await first.requests
        XCTAssertEqual(requests.count, 4)
    }

    func testIncompleteNonterminalPageFailsInsteadOfShiftingItems() async throws {
        let pager = FixedPageSourcePager<Int>()
        do {
            _ = try await pager.page(key: "broken", page: 1, pageSize: 20, sourcePageSize: 14) { number in
                ExternalSourcePage(items: [1], page: number, pageSize: 14, totalPages: 3)
            }
            XCTFail("缺失源页条目不能被拼成成功的分页")
        } catch {
            XCTAssertEqual(error as? ExternalSourceError, .invalidResponse)
        }
    }
}

private actor FixedPageFixture {
    let total: Int
    let pageSize: Int
    private(set) var requests: [Int] = []

    init(total: Int, pageSize: Int) {
        self.total = total
        self.pageSize = pageSize
    }

    func load(_ page: Int) -> ExternalSourcePage<Int> {
        requests.append(page)
        let start = (page - 1) * pageSize
        return ExternalSourcePage(items: Array(start..<min(total, start + pageSize)), page: page,
                                  pageSize: pageSize,
                                  totalPages: Pagination.pageCount(totalCount: total, pageSize: pageSize))
    }
}
