import XCTest
@testable import Neiro

final class SubtitleWorkManagementTests: XCTestCase {
    func testPaginationBounds4859WorksAndClampsAfterRemoval() {
        let first = SubtitleWorkPage(itemCount: 4_859, page: 1, pageSize: 40)
        XCTAssertEqual(first.totalPages, 122)
        XCTAssertEqual(first.range, 0..<40)
        let last = SubtitleWorkPage(itemCount: 4_859, page: 122, pageSize: 40)
        XCTAssertEqual(last.range, 4_840..<4_859)
        XCTAssertEqual(last.range.count, 19)
        let afterRemoval = SubtitleWorkPage(itemCount: 4_800, page: 122, pageSize: 40)
        XCTAssertEqual(afterRemoval.number, 120)
        XCTAssertEqual(afterRemoval.range, 4_760..<4_800)
        let empty = SubtitleWorkPage(itemCount: 0, page: 122, pageSize: 40)
        XCTAssertEqual(empty.number, 1)
        XCTAssertEqual(empty.totalPages, 1)
        XCTAssertTrue(empty.range.isEmpty)
        XCTAssertEqual(SubtitleWorkPage(itemCount: 4_859, page: 1, pageSize: 60).range, 0..<60)
    }

    func testPageFilteredAndWholeLibrarySelectionHaveSeparateScopes() {
        let folders = (0..<4_859).map { index in
            SubtitleWorkFolder(id: "work-\(index)", title: "Work \(index)", sourceID: nil,
                groupIDs: ["group-\(index)"], fileCount: 1, associationSummary: "", isFullyAssociated: index.isMultiple(of: 2))
        }
        var selection = SubtitleWorkSelection()
        let first = SubtitleWorkPage(itemCount: folders.count, page: 1, pageSize: 40)
        selection.select(Array(folders[first.range]))
        let next = SubtitleWorkPage(itemCount: folders.count, page: 2, pageSize: 40)
        selection.toggle(folders[next.range.lowerBound])
        XCTAssertEqual(selection.workCount(in: folders), 41)
        let filtered = folders.filter(SubtitleWorkAssociationFilter.unassociated.includes)
        let filteredPage = SubtitleWorkPage(itemCount: filtered.count, page: 1, pageSize: 20)
        selection.select(Array(filtered[filteredPage.range]))
        XCTAssertEqual(selection.workCount(in: folders), 41, "Filtering or changing page size must retain prior selections")
        selection.select(filtered)
        XCTAssertEqual(selection.workCount(in: filtered), filtered.count)
        XCTAssertTrue(selection.isSelected(folders[0]), "Selecting filtered results must preserve hidden choices")
        selection.select(folders)
        XCTAssertEqual(selection.workCount(in: folders), 4_859)
        let last = SubtitleWorkPage(itemCount: folders.count, page: 122, pageSize: 40)
        XCTAssertTrue(folders[last.range].allSatisfy(selection.isSelected))
        selection.clear()
        XCTAssertTrue(selection.groupIDs.isEmpty)
    }

    func testRJAndAssociationFiltersIncludeDetectedResolvedAndCatalogueScopes() {
        let projection = SubtitleLibraryBrowseProjection(snapshot: fixture())
        let query = SubtitleWorkFilter(query: "  rj123456\n")
        XCTAssertEqual(query, .sourceID("RJ00123456"))
        let matches = projection.folders(matching: query)
        XCTAssertEqual(matches.count, 4)
        XCTAssertEqual(Set(matches.flatMap(\.groupIDs)), ["a", "a-repeat", "pending", "other-catalogue", "reassociated"])
        XCTAssertEqual(Set(projection.folders(matching: query, association: .associated).flatMap(\.groupIDs)), ["other-catalogue"])
        XCTAssertEqual(projection.folders(matching: query, association: .unassociated).count, 3)
        let originalRJ = projection.folders(matching: SubtitleWorkFilter(query: "RJ654321"), association: .unassociated)
        XCTAssertEqual(originalRJ.flatMap(\.groupIDs), ["reassociated"])
        XCTAssertEqual(projection.folders(matching: .init(query: "  ")).count, projection.folders.count)
        for invalid in ["RJ12", "123456", "RJ00000000", "RJ1234567", "not-an-rj"] {
            let filter = SubtitleWorkFilter(query: invalid)
            XCTAssertEqual(filter, .invalid)
            XCTAssertTrue(projection.folders(matching: filter).isEmpty, "Invalid input must not become the complete library")
        }
    }

    func testMixedAssociationUsesSourceStateAndBecomesAssociatedAfterConfirmation() throws {
        var snapshot = fixture()
        let first = SubtitleLibraryBrowseProjection(snapshot: snapshot)
        let mixed = try XCTUnwrap(first.folder(containing: ["a", "a-repeat"]))
        XCTAssertFalse(mixed.isFullyAssociated)
        XCTAssertTrue(SubtitleWorkAssociationFilter.unassociated.includes(mixed))
        snapshot.groups[1].associationIssue = nil
        let confirmed = SubtitleLibraryBrowseProjection(snapshot: snapshot)
        let folder = try XCTUnwrap(confirmed.folder(containing: ["a", "a-repeat"]))
        XCTAssertTrue(folder.isFullyAssociated)
        XCTAssertFalse(SubtitleWorkAssociationFilter.unassociated.includes(folder))
    }

    func testMergeAndReassociationNeverExpandSelectedSourceGroups() throws {
        for moveSelected in [false, true] {
            var snapshot = fixture()
            let before = SubtitleLibraryBrowseProjection(snapshot: snapshot)
            var selection = SubtitleWorkSelection()
            selection.select([try XCTUnwrap(before.folder(containing: ["a", "a-repeat"]))])
            if moveSelected {
                snapshot.groups[0].resolvedWork = snapshot.groups[3].resolvedWork
                snapshot.groups[1].resolvedWork = snapshot.groups[3].resolvedWork
            } else {
                snapshot.groups[3].resolvedWork = snapshot.groups[0].resolvedWork
            }
            let after = SubtitleLibraryBrowseProjection(snapshot: snapshot)
            selection.reconcile(with: after.folders)
            let merged = try XCTUnwrap(after.folders.first { $0.groupIDs.contains("a") })
            XCTAssertTrue(merged.groupIDs.contains("other-catalogue"))
            XCTAssertTrue(selection.isPartiallySelected(merged))
            XCTAssertEqual(selection.groupIDs, ["a", "a-repeat"])
            let removal = after.removalScope(in: selection.groupIDs)
            XCTAssertEqual(removal.workCount, 1)
            XCTAssertEqual(removal.fileCount, 2)
            XCTAssertEqual(removal.entryIDs, ["a-first", "a-second", "a-repeat-first"])
            XCTAssertFalse(removal.groupIDs.contains("other-catalogue"))
        }
    }

    func testSplitAndFrozenRemovalKeepCountsAndSharedSourceBoundaries() throws {
        var snapshot = fixture()
        let before = SubtitleLibraryBrowseProjection(snapshot: snapshot)
        var selection = SubtitleWorkSelection()
        selection.select([try XCTUnwrap(before.folder(containing: ["a", "a-repeat"]))])
        let frozen = before.removalScope(in: selection.groupIDs)
        XCTAssertEqual(frozen.workCount, 1)
        XCTAssertEqual(frozen.fileCount, 2)
        XCTAssertEqual(frozen.entryIDs.count, 3, "Repeated imports are provenance, not additional displayed subtitles")
        snapshot.groups[1].resolvedWork = nil
        snapshot.entries.append(.init(id: "added-after-confirmation", packageID: "p1", groupID: "a", assetID: "shared",
            originalPath: "RJ123456/03.lrc", relativeTrackPath: "03.lrc"))
        let after = SubtitleLibraryBrowseProjection(snapshot: snapshot)
        selection.reconcile(with: after.folders)
        XCTAssertEqual(selection.groupIDs, frozen.groupIDs)
        XCTAssertEqual(selection.workCount(in: after.folders), 2)
        let refreshed = after.removalScope(in: selection.groupIDs)
        XCTAssertEqual(refreshed.workCount, 2)
        XCTAssertEqual(refreshed.fileCount, 4)
        XCTAssertFalse(frozen.entryIDs.contains("added-after-confirmation"))
        XCTAssertFalse(frozen.entryIDs.contains("other-first"))
        XCTAssertEqual(after.files(in: ["other-catalogue"]).first?.assetID, "shared")
        snapshot.entries.removeAll { $0.groupID == "a-repeat" }
        selection.reconcile(with: SubtitleLibraryBrowseProjection(snapshot: snapshot).folders)
        XCTAssertEqual(selection.groupIDs, ["a"])
    }

    private func fixture() -> SubtitleLibrarySnapshot {
        let work = SubtitleWorkReference(workID: 1, sourceID: "RJ123456", title: "First work")
        let other = SubtitleWorkReference(catalogueID: "other", workID: 1, sourceID: "RJ123456", title: "Other catalogue")
        let reassociated = SubtitleWorkReference(workID: 2, sourceID: "RJ123456", title: "Changed association")
        let unrelated = SubtitleWorkReference(workID: 3, sourceID: "RJ100001", title: "Unrelated")
        return SubtitleLibrarySnapshot(groups: [
            .init(id: "a", packageID: "p1", scopePath: "RJ123456", detectedSourceID: "RJ123456", recognitionIssue: nil, resolvedWork: work),
            .init(id: "a-repeat", packageID: "p2", scopePath: "RJ123456", detectedSourceID: "RJ123456", recognitionIssue: nil,
                  resolvedWork: work, associationIssue: "Confirmation needed"),
            .init(id: "pending", packageID: "p1", scopePath: "pending", detectedSourceID: "RJ123456", recognitionIssue: nil),
            .init(id: "other-catalogue", packageID: "p1", scopePath: "other", detectedSourceID: "RJ123456", recognitionIssue: nil, resolvedWork: other),
            .init(id: "reassociated", packageID: "p1", scopePath: "RJ654321", detectedSourceID: "RJ654321", recognitionIssue: nil,
                  resolvedWork: reassociated, associationIssue: "Confirmation needed"),
            .init(id: "unrelated", packageID: "p1", scopePath: "RJ100001", detectedSourceID: "RJ100001", recognitionIssue: nil, resolvedWork: unrelated)
        ], assets: [.init(id: "shared", relativeStoragePath: "Assets/shared.lrc", byteCount: 20, format: "lrc", isSynchronized: true)], entries: [
            entry("a-first", group: "a"), entry("a-second", group: "a", path: "02.lrc"),
            entry("a-repeat-first", group: "a-repeat", package: "p2"), entry("pending-first", group: "pending"),
            entry("other-first", group: "other-catalogue"), entry("reassociated-first", group: "reassociated"),
            entry("unrelated-first", group: "unrelated")
        ])
    }

    private func entry(_ id: String, group: String, package: String = "p1", path: String = "01.lrc") -> SubtitleLibraryEntry {
        .init(id: id, packageID: package, groupID: group, assetID: "shared",
              originalPath: "\(group)/\(path)", relativeTrackPath: path)
    }
}
