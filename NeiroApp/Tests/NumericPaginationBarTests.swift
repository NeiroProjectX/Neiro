import SwiftUI
import UIKit
import XCTest
@testable import Neiro

@MainActor
final class NumericPaginationBarTests: XCTestCase {
    func testPaginationOccupiesSpaceOnlyWhenMultiplePagesExist() {
        for total in [0, 1, 2] {
            let host = UIHostingController(rootView:
                NumericPaginationBar(page: .constant(1), totalPages: total, pageSize: .constant(20))
                    .environment(FloatingPanelCoordinator()))
            let size = host.sizeThatFits(in: CGSize(width: 320, height: 1000))
            if total <= 1 {
                XCTAssertEqual(size.height, 0, accuracy: 0.5, "单页结果不应留下控件或顶部留白")
            } else {
                XCTAssertGreaterThan(size.height, 44, "多页结果仍应显示分页与每页数量控件")
            }
        }
    }

    func testPaginationRemainsVisibleWhenSinglePageCoversAllItemsAboveThreshold() {
        let host = UIHostingController(rootView:
            NumericPaginationBar(page: .constant(1), totalPages: 1, pageSize: .constant(100), totalCount: 86)
                .environment(FloatingPanelCoordinator()))
        let size = host.sizeThatFits(in: CGSize(width: 390, height: 1000))
        XCTAssertGreaterThan(size.height, 44, "单页覆盖全部作品但总数超过最小分页阈值时应保留每页数量与总页数行")
    }

    func testLastPageRetainsFirstAndLastPageNumbers() {
        XCTAssertEqual(NumericPaginationBar.pageSlots(current: 3123, total: 3123),
                       [.page(1), .ellipsis, .page(3120), .page(3121), .page(3122), .page(3123)])
    }

    func testFirstPageRetainsFourStartingCandidatesAndLastPage() {
        XCTAssertEqual(NumericPaginationBar.pageSlots(current: 1, total: 552),
                       [.page(1), .page(2), .page(3), .page(4), .ellipsis, .page(552)])
    }

    func testMiddlePageKeepsBothBoundariesAlongsideItsNeighbors() {
        XCTAssertEqual(NumericPaginationBar.pageSlots(current: 25, total: 552),
                       [.page(1), .ellipsis, .page(24), .page(25), .page(26), .ellipsis, .page(552)])
        XCTAssertEqual(NumericPaginationBar.pageSlots(current: 1562, total: 3123),
                       [.page(1), .ellipsis, .page(1561), .page(1562), .page(1563), .ellipsis, .page(3123)])
    }

    func testSmallAndEmptyResultsNeverProduceInvalidCandidates() {
        XCTAssertEqual(NumericPaginationBar.pageSlots(current: 1, total: 0), [.page(1)])
        XCTAssertEqual(NumericPaginationBar.pageSlots(current: 1, total: 1), [.page(1)])
        XCTAssertEqual(NumericPaginationBar.pageSlots(current: 2, total: 2), [.page(1), .page(2)])
    }

    func testStalePageAfterResultCountChangesIsClamped() {
        XCTAssertEqual(NumericPaginationBar.pageSlots(current: 3123, total: 5),
                       [.page(1), .page(2), .page(3), .page(4), .page(5)])
        XCTAssertEqual(NumericPaginationBar.pageSlots(current: 0, total: 6),
                       [.page(1), .page(2), .page(3), .page(4), .ellipsis, .page(6)])
    }

    func testIndexedPageSlotsAssignStablePageIDsAndDistinctEllipses() {
        let slots = NumericPaginationBar.indexedPageSlots(current: 25, total: 552)
        XCTAssertEqual(slots.map(\.id), [1, -2, 24, 25, 26, -6, 552])
    }
}
