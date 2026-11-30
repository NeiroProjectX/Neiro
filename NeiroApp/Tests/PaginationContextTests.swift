import XCTest
@testable import Neiro

final class PaginationContextTests: XCTestCase {
    func testReturningFromPlayerKeepsPageWithinSameSessionAndFilter() {
        var context = PaginationContext()
        XCTAssertEqual(context.page(for: "session-1|owned", retaining: 1), 1)
        XCTAssertEqual(context.page(for: "session-1|owned", retaining: 7), 7)
        XCTAssertEqual(context.page(for: "session-1|owned", retaining: 7), 7)
    }

    func testChangingFilterOrPlaylistStartsFirstPage() {
        var context = PaginationContext()
        _ = context.page(for: "session-1|owned", retaining: 1)
        XCTAssertEqual(context.page(for: "session-1|liked", retaining: 7), 1)
        XCTAssertEqual(context.page(for: "session-1|playlist-A", retaining: 3), 1)
        XCTAssertEqual(context.page(for: "session-1|playlist-B", retaining: 3), 1)
    }

    func testSameAccountReloginUsesNewSessionContext() {
        var context = PaginationContext()
        _ = context.page(for: "account-A|revision-1|playlist-A", retaining: 1)
        XCTAssertEqual(context.page(for: "account-A|revision-2|playlist-A", retaining: 4), 1)
        XCTAssertEqual(context.page(for: "account-A|revision-2|playlist-A", retaining: 2), 2)
    }

    func testManualPaginationRemainsAuthoritativeOnRepeatedAppearance() {
        var context = PaginationContext()
        _ = context.page(for: "session-1|listening", retaining: 1)
        XCTAssertEqual(context.page(for: "session-1|listening", retaining: 3), 3)
        XCTAssertEqual(context.page(for: "session-1|listening", retaining: 2), 2)
    }
}
