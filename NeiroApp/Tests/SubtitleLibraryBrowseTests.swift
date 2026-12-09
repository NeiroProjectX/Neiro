import SwiftUI
import XCTest
@testable import Neiro

final class SubtitleLibraryBrowseTests: XCTestCase {
    func testWorkFoldersMergeImportBatchesAndKeepDifferentWorksSeparate() throws {
        let projection = SubtitleLibraryBrowseProjection(snapshot: fixture())
        XCTAssertEqual(projection.folders.count, 2)
        let first = try XCTUnwrap(projection.folders.first { $0.title == "Synthetic A" })
        XCTAssertEqual(first.groupIDs, ["a1", "a2"])
        XCTAssertEqual(first.fileCount, 2)
        XCTAssertEqual(projection.files(in: first.groupIDs).count, first.fileCount)
    }

    func testFileRemovalIDsStayInsideTheSelectedWorkEvenWhenAssetIsShared() throws {
        let projection = SubtitleLibraryBrowseProjection(snapshot: fixture())
        let rows = projection.files(in: ["a1", "a2"])
        let first = try XCTUnwrap(rows.first { $0.title == "first.lrc" })
        XCTAssertEqual(first.entryIDs, ["entry-a1", "entry-a2"])
        XCTAssertFalse(first.entryIDs.contains("entry-b"))
        XCTAssertEqual(rows.count, 2, "Identical bytes at a different path remain independently manageable")
    }

    func testIdenticalRJDoesNotMergeDifferentCatalogueWorks() {
        var snapshot = fixture()
        snapshot.groups[2].resolvedWork = .init(catalogueID: "other", workID: 101,
                                                sourceID: "RJ100001", title: "Synthetic B")
        XCTAssertEqual(SubtitleLibraryBrowseProjection(snapshot: snapshot).folders.count, 2)
    }

    func testUnknownAndConflictingGroupsDoNotBecomeOneInventedWork() {
        var snapshot = fixture()
        snapshot.groups = [
            .init(id: "a1", packageID: "p1", scopePath: "one", detectedSourceID: nil,
                  recognitionIssue: nil, resolvedWork: nil),
            .init(id: "a2", packageID: "p2", scopePath: "two", detectedSourceID: "RJ100001",
                  recognitionIssue: "Synthetic conflict", resolvedWork: nil),
            .init(id: "b", packageID: "p3", scopePath: "three", detectedSourceID: "RJ100001",
                  recognitionIssue: nil, resolvedWork: nil)
        ]
        XCTAssertEqual(SubtitleLibraryBrowseProjection(snapshot: snapshot).folders.count, 3)
    }

    func testAmbiguousCatalogueAssociationsKeepSourceScopesSeparate() {
        var snapshot = fixture()
        for index in [0, 1] {
            snapshot.groups[index].resolvedWork = nil
            snapshot.groups[index].associationIssue = "Several catalogues use the same RJ"
        }
        let projection = SubtitleLibraryBrowseProjection(snapshot: snapshot)
        XCTAssertEqual(projection.folders.count, 3)
        XCTAssertEqual(projection.folder(containing: ["a1"])?.groupIDs, ["a1"])
        XCTAssertNil(projection.folder(containing: ["a1", "a2"]))
        let rows = projection.files(in: ["a1", "a2"])
        XCTAssertEqual(rows.count, 3, "A previous folder scope must not merge files from now ambiguous works")
        XCTAssertTrue(rows.allSatisfy { $0.entryIDs.count == 1 })
    }

    func testAssociationIsNotMisreportedAsAnAudioBindingAndWarningsAreNotFailures() {
        var snapshot = fixture()
        snapshot.assets[0].parseIssue = "Synthetic timing warning"
        let first = SubtitleLibraryBrowseProjection(snapshot: snapshot).files(in: ["a1"])
        XCTAssertTrue(first.allSatisfy { $0.matchSummary == "已关联作品 · 播放时匹配" })
        snapshot.bindings = [.init(context: .init(workID: 101, sourceID: "RJ100001",
                                                 relativePath: ["audio.mp3"], trackHash: nil, duration: 10),
                                  selection: .asset("shared"))]
        let projection = SubtitleLibraryBrowseProjection(snapshot: snapshot)
        XCTAssertTrue(projection.files(in: ["a1"]).allSatisfy { $0.matchSummary == "已绑定 1 个音轨" })
        XCTAssertEqual(projection.files(in: ["b"]).first?.matchSummary, "已关联作品 · 播放时匹配")
    }

    func testNormalizedPathsPreserveStableFileIdentityAndSelectedImportScope() throws {
        var snapshot = fixture()
        for (index, path) in ["mp3/Caf\u{00E9}.lrc", "mp3/Cafe\u{0301}.lrc"].enumerated() {
            let entry = snapshot.entries[index]
            snapshot.entries[index] = .init(id: entry.id, packageID: entry.packageID, groupID: entry.groupID,
                assetID: entry.assetID, originalPath: "RJ100001/\(path)", relativeTrackPath: path)
        }
        let projection = SubtitleLibraryBrowseProjection(snapshot: snapshot)
        let row = try XCTUnwrap(projection.files(in: ["a1", "a2"]).first { $0.entryIDs.contains("entry-a1") })
        XCTAssertEqual(row.entryIDs, ["entry-a1", "entry-a2"])
        // Fixed compatibility vector for the existing work + content + NFC-path identity.
        XCTAssertEqual(row.id, "e56caeea86ccfafe1e36c0ae7f42b6122cac49315be0ca56e012af5b787d6b35")
        let singleImport = try XCTUnwrap(projection.files(in: ["a2"]).first)
        XCTAssertEqual(singleImport.id, row.id)
        XCTAssertEqual(singleImport.entryIDs, ["entry-a2"])
        XCTAssertEqual(projection.folder(containing: ["a2"])?.fileCount, 1)
    }

    func testThirtyThousandWorksKeepSharedAssetRemovalAndCatalogueBoundaries() throws {
        let workCount = 30_000, filesPerWork = 6
        let snapshot = largeFixture(workCount: workCount, filesPerWork: filesPerWork)
        XCTAssertEqual(snapshot.entries.count, 180_000)
        let started = ProcessInfo.processInfo.systemUptime
        let projection = SubtitleLibraryBrowseProjection(snapshot: snapshot)
        let projectionSeconds = ProcessInfo.processInfo.systemUptime - started
        XCTAssertEqual(projection.folders.count, workCount)
        XCTAssertEqual(projection.folders.reduce(0) { $0 + $1.fileCount }, workCount * filesPerWork - 1)

        let lookupStarted = ProcessInfo.processInfo.systemUptime
        for index in stride(from: 0, to: workCount, by: 1_000) {
            let folder = try XCTUnwrap(projection.folder(containing: ["group-\(index)"]))
            let rows = projection.files(in: folder.groupIDs)
            XCTAssertEqual(rows.count, index == 0 ? filesPerWork - 1 : filesPerWork)
            XCTAssertEqual(folder.fileCount, rows.count)
            XCTAssertTrue(rows.allSatisfy { row in
                row.entryIDs.allSatisfy { $0.hasPrefix("entry-\(index)-") }
            })
            XCTAssertTrue(rows.allSatisfy { $0.matchSummary == "已绑定 \(index == 0 ? 2 : 1) 个音轨" })
        }

        let first = try XCTUnwrap(projection.folder(containing: ["group-0", "group-0-repeat"]))
        XCTAssertEqual(first.groupIDs, ["group-0", "group-0-repeat"])
        let shared = try XCTUnwrap(projection.files(in: first.groupIDs).first { $0.title == "0.lrc" })
        XCTAssertEqual(shared.entryIDs, ["entry-0-0", "entry-0-5"])
        let repeatedImport = try XCTUnwrap(projection.folder(containing: ["group-0-repeat"]))
        XCTAssertEqual(repeatedImport.fileCount, 1)
        XCTAssertEqual(projection.files(in: repeatedImport.groupIDs).first?.entryIDs, ["entry-0-5"])

        let otherCatalogue = try XCTUnwrap(projection.folder(containing: ["group-\(workCount - 1)"]))
        XCTAssertEqual(otherCatalogue.sourceID, first.sourceID)
        XCTAssertNotEqual(otherCatalogue.id, first.id)
        XCTAssertNil(projection.folder(containing: ["group-0", "group-\(workCount - 1)"]))
        let otherRows = projection.files(in: otherCatalogue.groupIDs)
        XCTAssertEqual(otherRows.count, filesPerWork)
        XCTAssertTrue(otherRows.allSatisfy { $0.matchSummary == "已关联作品 · 播放时匹配" })
        let otherShared = try XCTUnwrap(otherRows.first { $0.title == "0.lrc" })
        XCTAssertEqual(otherShared.assetID, shared.assetID)
        XCTAssertNotEqual(otherShared.id, shared.id)
        XCTAssertEqual(otherShared.entryIDs, ["entry-\(workCount - 1)-0"])
        let lookupSeconds = ProcessInfo.processInfo.systemUptime - lookupStarted
        print("SUBTITLE_BROWSE_SCALE works=\(workCount) entries=\(snapshot.entries.count) bindings=\(snapshot.bindings.count) projection_seconds=\(String(format: "%.3f", projectionSeconds)) lookup_seconds=\(String(format: "%.3f", lookupSeconds))")
    }

    @MainActor
    func testSelectionMarkRendersOpaqueRedWithWhiteCheckInBothThemes() throws {
        for scheme in [ColorScheme.light, .dark] {
            let renderer = ImageRenderer(content: SubtitleSelectionMark(isSelected: true).environment(\.colorScheme, scheme))
            renderer.scale = 1
            let rendered = try XCTUnwrap(renderer.uiImage)
            let cgImage = try XCTUnwrap(rendered.cgImage)
            var pixels = [UInt8](repeating: 0, count: 22 * 22 * 4)
            let context = try XCTUnwrap(CGContext(data: &pixels, width: 22, height: 22, bitsPerComponent: 8,
                bytesPerRow: 22 * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: 22, height: 22))
            var red = 0, white = 0
            for i in stride(from: 0, to: pixels.count, by: 4) where pixels[i + 3] > 240 {
                if pixels[i] > 150 && pixels[i + 1] < 110 && pixels[i + 2] < 110 { red += 1 }
                if pixels[i] > 235 && pixels[i + 1] > 235 && pixels[i + 2] > 235 { white += 1 }
            }
            XCTAssertGreaterThan(red, 180)
            XCTAssertGreaterThan(white, 8)
        }
    }

    private func fixture() -> SubtitleLibrarySnapshot {
        let workA = SubtitleWorkReference(workID: 101, sourceID: "RJ100001", title: "Synthetic A")
        let workB = SubtitleWorkReference(workID: 202, sourceID: "RJ100002", title: "Synthetic B")
        return SubtitleLibrarySnapshot(groups: [
            .init(id: "a1", packageID: "p1", scopePath: "RJ100001", detectedSourceID: "RJ100001", recognitionIssue: nil, resolvedWork: workA),
            .init(id: "a2", packageID: "p2", scopePath: "RJ100001", detectedSourceID: "RJ100001", recognitionIssue: nil, resolvedWork: workA),
            .init(id: "b", packageID: "p3", scopePath: "RJ100002", detectedSourceID: "RJ100002", recognitionIssue: nil, resolvedWork: workB)
        ], assets: [.init(id: "shared", relativeStoragePath: "Assets/shared.lrc", byteCount: 20, format: "lrc", isSynchronized: true)], entries: [
            .init(id: "entry-a1", packageID: "p1", groupID: "a1", assetID: "shared", originalPath: "RJ100001/mp3/first.lrc", relativeTrackPath: "mp3/first.lrc"),
            .init(id: "entry-a2", packageID: "p2", groupID: "a2", assetID: "shared", originalPath: "RJ100001/mp3/first.lrc", relativeTrackPath: "mp3/first.lrc"),
            .init(id: "entry-a-other", packageID: "p1", groupID: "a1", assetID: "shared", originalPath: "RJ100001/wav/second.lrc", relativeTrackPath: "wav/second.lrc"),
            .init(id: "entry-b", packageID: "p3", groupID: "b", assetID: "shared", originalPath: "RJ100002/mp3/first.lrc", relativeTrackPath: "mp3/first.lrc")
        ])
    }

    private func largeFixture(workCount: Int, filesPerWork: Int) -> SubtitleLibrarySnapshot {
        // Only metadata is needed to exercise projection cost and shared-content boundaries.
        var snapshot = SubtitleLibrarySnapshot(assets: [
            .init(id: "shared", relativeStoragePath: "Assets/shared.lrc", byteCount: 20,
                  format: "lrc", isSynchronized: true)
        ])
        snapshot.groups.reserveCapacity(workCount + 1)
        snapshot.entries.reserveCapacity(workCount * filesPerWork)
        snapshot.bindings.reserveCapacity(workCount + 1)
        for index in 0..<workCount {
            let otherCatalogue = index == workCount - 1
            let rj = "RJ\(10_000_000 + (otherCatalogue ? 0 : index))"
            let work = SubtitleWorkReference(catalogueID: otherCatalogue ? "other" : "asmr.one",
                workID: otherCatalogue ? 1 : index + 1, sourceID: rj, title: "Synthetic work \(index)")
            let groupID = "group-\(index)"
            snapshot.groups.append(.init(id: groupID, packageID: "p1", scopePath: rj,
                detectedSourceID: rj, recognitionIssue: nil, resolvedWork: work))
            if index == 0 {
                snapshot.groups.append(.init(id: groupID + "-repeat", packageID: "p2", scopePath: rj,
                    detectedSourceID: rj, recognitionIssue: nil, resolvedWork: work))
            }
            for track in 0..<filesPerWork {
                let repeatedImport = index == 0 && track == filesPerWork - 1
                let path = "mp3/\(repeatedImport ? 0 : track).lrc"
                snapshot.entries.append(.init(id: "entry-\(index)-\(track)", packageID: repeatedImport ? "p2" : "p1",
                    groupID: repeatedImport ? groupID + "-repeat" : groupID, assetID: "shared",
                    originalPath: "\(rj)/\(path)", relativeTrackPath: path))
            }
            snapshot.bindings.append(.init(context: .init(catalogueID: work.catalogueID, workID: work.workID,
                sourceID: rj, relativePath: ["audio.mp3"], trackHash: nil, duration: 10),
                selection: otherCatalogue ? .remote : .asset("shared")))
        }
        snapshot.bindings.append(.init(context: .init(workID: 1, sourceID: "RJ10000000",
            relativePath: ["second.mp3"], trackHash: nil, duration: 10), selection: .asset("shared")))
        return snapshot
    }

    func testPackageFolderLookupAndLookupCountsUsePrecomputedIndexes() throws {
        let projection = SubtitleLibraryBrowseProjection(snapshot: fixture())
        XCTAssertEqual(projection.folders(inPackage: "p1").first?.groupIDs, ["a1", "a2"])
        XCTAssertEqual(projection.folders(inPackage: "p2").first?.groupIDs, ["a1", "a2"])
        XCTAssertEqual(projection.folders(inPackage: "p3").first?.title, "Synthetic B")
        XCTAssertTrue(projection.folders(inPackage: "missing").isEmpty)
        XCTAssertEqual(projection.pendingLookupGroupCount, 0, "fixture 全部已关联")
        XCTAssertEqual(projection.lookupMissedGroupCount, 0)

        var mixed = fixture()
        mixed.groups[0].resolvedWork = nil
        mixed.groups[2].lookupMissed = true
        mixed.groups[2].resolvedWork = nil
        let projection2 = SubtitleLibraryBrowseProjection(snapshot: mixed)
        XCTAssertEqual(projection2.pendingLookupGroupCount, 1)
        XCTAssertEqual(projection2.lookupMissedGroupCount, 1, "已确认未收录且未关联的组单独计数")
    }

    func testTitleSearchPackageFilterAndFileMetadataProjection() throws {
        let projection = SubtitleLibraryBrowseProjection(snapshot: fixture())
        let byTitle = projection.folders(matchingQuery: "synthetic b")
        XCTAssertEqual(byTitle.map(\.sourceID), ["RJ100002"])
        let scoped = projection.folders(matchingQuery: "", association: .associated, packageID: "p1")
        XCTAssertEqual(scoped.count, 1)
        XCTAssertEqual(Set(scoped.flatMap(\.groupIDs)), ["a1", "a2"])
        let emptyPackagePending = projection.folders(matchingQuery: "", association: .unassociated, packageID: "p1")
        XCTAssertTrue(emptyPackagePending.isEmpty)

        var mixed = fixture()
        mixed.bindings = [
            .init(context: .init(workID: 101, sourceID: "RJ100001", relativePath: ["01.mp3"], trackHash: nil, duration: 10),
                  selection: .asset("shared"))
        ]
        let fileProjection = SubtitleLibraryBrowseProjection(snapshot: mixed)
        let firstItem = try XCTUnwrap(fileProjection.files(in: ["a1"]).first)
        XCTAssertEqual(firstItem.format, "LRC")
        XCTAssertEqual(firstItem.boundTrackCount, 1)
        XCTAssertFalse(firstItem.needsParseReview)
    }
}
