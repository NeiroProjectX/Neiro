import XCTest
@testable import Neiro

final class AdvancedSearchEntitySelectionTests: XCTestCase {
    func testMultipleTagsProduceOneOrderedTokenBatch() throws {
        var selection = AdvancedSearchEntitySelection()
        selection.toggle(try entity(id: "1", name: "耳语"))
        selection.toggle(try entity(id: "2", name: "雨声"))
        XCTAssertEqual(selection.tokens(namespace: .tag, negated: false), [
            .structured(namespace: .tag, value: "耳语", negated: false),
            .structured(namespace: .tag, value: "雨声", negated: false)
        ])
    }

    func testLowWeightTagExclusionsKeepNamespaceAndRoundTrip() throws {
        var selection = AdvancedSearchEntitySelection()
        selection.toggle(try entity(id: "1", name: "日常 对话"))
        selection.toggle(try entity(id: "2", name: "雨声"))
        let tokens = selection.tokens(namespace: .tagw, negated: true)
        XCTAssertEqual(tokens, [
            .structured(namespace: .tagw, value: "日常 对话", negated: true),
            .structured(namespace: .tagw, value: "雨声", negated: true)
        ])
        XCTAssertEqual(SearchExpression.parse(SearchExpression.serialize(tokens)), tokens)
    }

    func testSelectingTheSameIdentityAgainRemovesIt() throws {
        var selection = AdvancedSearchEntitySelection()
        selection.toggle(try entity(id: "1", name: "耳语", count: 10))
        selection.toggle(try entity(id: "2", name: "雨声"))
        selection.toggle(try entity(id: "1", name: "耳语", count: 11))
        XCTAssertEqual(selection.entities.map(\.id), ["2"])
    }

    func testResetPreventsIdentityCollisionWhenSwitchingEntityTypes() throws {
        var selection = AdvancedSearchEntitySelection()
        selection.toggle(try entity(id: "1", name: "耳语"))
        selection.removeAll()
        selection.toggle(try entity(id: "1", name: "声优 A"))
        XCTAssertEqual(selection.tokens(namespace: .va, negated: false), [
            .structured(namespace: .va, value: "声优 A", negated: false)
        ])
    }

    func testMalformedCandidatesCannotBecomeConditions() throws {
        var selection = AdvancedSearchEntitySelection()
        selection.toggle(try entity(id: "", name: "耳语"))
        selection.toggle(try entity(id: "2", name: "  \n"))
        XCTAssertTrue(selection.tokens(namespace: .tag, negated: false).isEmpty)
    }

    func testAPIQueryExpressionStripsZeroPaddingOnLegacyRJAndPreservesEightDigitRJ() {
        XCTAssertEqual(SearchViewModel.apiQueryExpression(for: "\"RJ00910001\""), "\"RJ910001\"")
        XCTAssertEqual(SearchViewModel.apiQueryExpression(for: "\"rj00060049\""), "\"RJ060049\"")
        XCTAssertEqual(SearchViewModel.apiQueryExpression(for: "\"RJ01612762\""), "\"RJ01612762\"")
        XCTAssertEqual(SearchViewModel.apiQueryExpression(for: "-\"RJ00910001\""), "-\"RJ910001\"")
        XCTAssertEqual(SearchViewModel.apiQueryExpression(for: "\"RJ00910001 耳语\"\n$tag:纯爱$"),
                       "\"RJ910001 耳语\"\n$tag:纯爱$")
    }

    @MainActor
    func testSearchViewModelSortAndSubtitleFilterState() async {
        let vm = SearchViewModel(api: AsmrAPI())
        XCTAssertEqual(vm.order, .createdAt)
        XCTAssertEqual(vm.sort, .desc)
        XCTAssertFalse(vm.subtitle)

        await vm.selectOrder(.nsfw)
        XCTAssertEqual(vm.order, .nsfw)
        XCTAssertEqual(vm.sort, .asc)

        await vm.toggleSortDirection()
        XCTAssertEqual(vm.sort, .desc)

        await vm.selectOrder(.random)
        XCTAssertEqual(vm.order, .random)
        XCTAssertEqual(vm.sort, .desc)

        await vm.toggleSubtitle()
        XCTAssertTrue(vm.subtitle)

        await vm.selectOrder(.userRating)
        await vm.resetForAccountChange(isAuthenticated: false)
        XCTAssertEqual(vm.order, .createdAt)
        XCTAssertEqual(vm.sort, .desc)

        vm.reset()
        XCTAssertEqual(vm.order, .createdAt)
        XCTAssertEqual(vm.sort, .desc)
        XCTAssertFalse(vm.subtitle)
    }

    private func entity(id: String, name: String, count: Int = 1) throws -> SearchEntity {
        let object: [String: Any] = ["id": id, "name": name, "count": count]
        let data = try JSONSerialization.data(withJSONObject: object)
        return try JSONDecoder().decode(SearchEntity.self, from: data)
    }
}
