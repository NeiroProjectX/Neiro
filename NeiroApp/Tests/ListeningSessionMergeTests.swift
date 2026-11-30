import XCTest
@testable import Neiro

final class ListeningSessionMergeTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_767_225_600)

    private func rec(_ id: String, workID: Int = 1, offset: TimeInterval = 0,
                     endOffset: TimeInterval? = nil, seconds: Double = 100,
                     hash: String? = "hash-a", title: String = "同名音轨",
                     source: String = "source-a", day: String = "2026-01-01",
                     completed: Bool = false, workTitle: String = "作品",
                     circle: String = "社团", trackCount: Int = 1) -> ListeningSessionRecord {
        let start = base.addingTimeInterval(offset)
        let end = endOffset.map { base.addingTimeInterval($0) }
        return ListeningSessionRecord(from: ListeningSession(
            sessionID: id, workID: workID, trackHash: hash, trackTitle: title,
            startedAt: start, endedAt: end, listenSeconds: seconds,
            isClosed: end != nil, revision: 1, createdAt: start, updatedAt: end ?? start,
            workTitle: workTitle, circleName: circle, sourceID: source,
            lastActiveAt: end ?? start, trackCount: trackCount,
            completed: completed, statisticalDay: day))
    }

    private func group(_ records: [ListeningSessionRecord]) throws -> TimelineListeningSession {
        let groups = ListeningSessionMerge.mergeAdjacent(records, gapTolerance: .infinity)
        XCTAssertEqual(groups.count, 1)
        return try XCTUnwrap(groups.first)
    }

    func testEmptyReturnsEmpty() {
        XCTAssertEqual(ListeningSessionMerge.mergeAdjacent([]), [])
    }

    func testSinglePreservesOriginalRecordAndMetadata() throws {
        let record = rec("a", workID: 7, offset: 60, endOffset: 180, seconds: 120,
                         completed: true, trackCount: 3)
        let item = try group([record])
        XCTAssertEqual(item.records, [record])
        XCTAssertEqual(item.sessionIDs, ["a"])
        XCTAssertEqual(item.workID, 7)
        XCTAssertEqual(item.workTitle, "作品")
        XCTAssertEqual(item.circleName, "社团")
        XCTAssertEqual(item.lastTrackTitle, "同名音轨")
        XCTAssertEqual(item.sourceID, "source-a")
        XCTAssertEqual(item.statisticalDay, "2026-01-01")
        XCTAssertEqual(item.listenSeconds, 120)
        XCTAssertEqual(item.trackCount, 1, "精确音轨身份不能由旧累计字段重复计数")
        XCTAssertEqual(item.sessionCount, 1)
        XCTAssertEqual(item.startedAt, record.startedAt)
        XCTAssertEqual(item.endedAt, record.endedAt)
        XCTAssertTrue(item.completed)
        XCTAssertFalse(item.isMerged)
    }

    func testDefaultGapMergesTouchingSessions() throws {
        let records = [rec("a", endOffset: 60), rec("b", offset: 60, endOffset: 120)]
        let groups = ListeningSessionMerge.mergeAdjacent(records)
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(try XCTUnwrap(groups.first).records, records)
    }

    func testDefaultGapDoesNotMergeSeparatedSessions() {
        let records = [rec("a", endOffset: 60), rec("b", offset: 61)]
        XCTAssertEqual(ListeningSessionMerge.mergeAdjacent(records).count, 2)
    }

    func testGapToleranceAllowsOnlyBoundedGap() {
        let records = [rec("a", endOffset: 60), rec("b", offset: 90)]
        XCTAssertEqual(ListeningSessionMerge.mergeAdjacent(records, gapTolerance: 30).count, 1)
        XCTAssertEqual(ListeningSessionMerge.mergeAdjacent(records, gapTolerance: 29).count, 2)
    }

    func testInfiniteToleranceMergesSameDaySeparatedTracks() throws {
        let records = [rec("a", endOffset: 60), rec("b", offset: 3_600, hash: "hash-b")]
        let item = try group(records)
        XCTAssertEqual(item.sessionCount, 2)
        XCTAssertEqual(item.trackCount, 2)
        XCTAssertTrue(item.isMerged)
    }

    func testOtherWorkInterruptsGroupEvenWithInfiniteTolerance() {
        let records = [rec("a"), rec("b", workID: 2, offset: 60), rec("c", offset: 120)]
        let groups = ListeningSessionMerge.mergeAdjacent(records, gapTolerance: .infinity)
        XCTAssertEqual(groups.map(\.sessionIDs), [["c"], ["b"], ["a"]])
    }

    func testDifferentSourcesNeverMerge() {
        let records = [rec("a"), rec("b", offset: 60, source: "source-b")]
        let groups = ListeningSessionMerge.mergeAdjacent(records, gapTolerance: .infinity)
        XCTAssertEqual(groups.map(\.sourceID), ["source-b", "source-a"])
    }

    func testDifferentStatisticalDaysNeverMerge() {
        let records = [rec("a", endOffset: 60), rec("b", offset: 60, day: "2026-01-02")]
        let groups = ListeningSessionMerge.mergeAdjacent(records, gapTolerance: .infinity)
        XCTAssertEqual(groups.map(\.statisticalDay), ["2026-01-02", "2026-01-01"])
    }

    func testPersistedStatisticalDayControlsBoundary() throws {
        // 不用设备当前时区重新划分已固化的统计日。
        let records = [rec("a"), rec("b", offset: 90_000)]
        XCTAssertEqual(try group(records).sessionCount, 2)
    }

    func testMissingStatisticalDayDoesNotMergeUnknownBoundaries() {
        let records = [rec("a", day: ""), rec("b", offset: 90_000, day: "")]
        XCTAssertEqual(ListeningSessionMerge.mergeAdjacent(records, gapTolerance: .infinity).count, 2)
    }

    func testSameTitleDifferentHashesKeepDistinctTrackIdentity() throws {
        let records = [rec("a", hash: "folder-a/file"), rec("b", offset: 60, hash: "folder-b/file")]
        let item = try group(records)
        XCTAssertEqual(item.trackCount, 2)
        XCTAssertEqual(item.entries.map(\.trackNumber), [1, 2])
        XCTAssertTrue(item.entries.allSatisfy(\.hasDuplicateTitle))
        XCTAssertEqual(item.entries.map(\.record), records)
    }

    func testSameHashRepeatedListeningKeepsEachTimelineEntry() throws {
        let records = [rec("a"), rec("b", offset: 120), rec("c", offset: 240)]
        let item = try group(records)
        XCTAssertEqual(item.trackCount, 1)
        XCTAssertEqual(item.sessionCount, 3)
        XCTAssertEqual(item.entries.map(\.trackNumber), [1, 1, 1])
        XCTAssertEqual(item.entries.map(\.uniqueSessionID), ["a", "b", "c"])
        XCTAssertFalse(item.entries.contains(where: \.hasDuplicateTitle))
    }

    func testRepeatedHashKeepsNumberWhenOtherTrackIntervenes() throws {
        let item = try group([rec("a"), rec("b", offset: 60, hash: "hash-b"), rec("c", offset: 120)])
        XCTAssertEqual(item.entries.map(\.trackNumber), [1, 2, 1])
        XCTAssertEqual(item.trackCount, 2)
    }

    func testMissingHashesUseSessionIdentityNotTitle() throws {
        let item = try group([rec("a", hash: nil), rec("b", offset: 60, hash: ""),
                              rec("c", offset: 120, hash: " \n")])
        XCTAssertEqual(item.trackCount, 3)
        XCTAssertEqual(item.entries.map(\.trackNumber), [1, 2, 3])
        XCTAssertTrue(item.entries.allSatisfy(\.hasDuplicateTitle))
    }

    func testUnknownTrackAndSessionIdentityRetainsSeparateEntries() throws {
        let item = try group([rec("", hash: nil), rec("", hash: nil)])
        XCTAssertEqual(item.trackCount, 2)
        XCTAssertEqual(Set(item.entries.map(\.id)).count, 2)
        XCTAssertNil(item.deletableSessionIDs)
        XCTAssertTrue(item.entries.allSatisfy { $0.uniqueSessionID == nil })
    }

    func testListenSecondsAccumulateWithoutCountingIdleGap() throws {
        let item = try group([rec("a", endOffset: 120, seconds: 120),
                              rec("b", offset: 3_600, endOffset: 3_780, seconds: 180)])
        XCTAssertEqual(item.listenSeconds, 300)
        XCTAssertEqual(item.startedAt, base)
        XCTAssertEqual(item.endedAt, base.addingTimeInterval(3_780))
    }

    func testInvalidListenSecondsDoNotPolluteAggregate() throws {
        let item = try group([rec("a", seconds: .nan), rec("b", offset: 60, seconds: .infinity),
                              rec("c", offset: 120, seconds: -50), rec("d", offset: 180, seconds: 100)])
        XCTAssertEqual(item.listenSeconds, 100)
    }

    func testMetadataUsesLatestAndCompletedPropagates() throws {
        let item = try group([rec("a", completed: true),
                              rec("b", offset: 60, title: "最新音轨", workTitle: "最新作品", circle: "最新社团")])
        XCTAssertEqual(item.workTitle, "最新作品")
        XCTAssertEqual(item.circleName, "最新社团")
        XCTAssertEqual(item.lastTrackTitle, "最新音轨")
        XCTAssertTrue(item.completed)
    }

    func testOverlapRetainsLatestEndAndDefaultMerge() throws {
        let records = [rec("a", endOffset: 600), rec("b", offset: 60, endOffset: 120),
                       rec("c", offset: 180, endOffset: 240)]
        let groups = ListeningSessionMerge.mergeAdjacent(records)
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(try XCTUnwrap(groups.first).endedAt, base.addingTimeInterval(600))
    }

    func testCoverProviderUsesEarliestRecord() throws {
        let records = [rec("b", offset: 60), rec("a")]
        var requestedIDs: [String] = []
        let cover = URL(string: "https://example.com/cover.jpg")!
        let groups = ListeningSessionMerge.mergeAdjacent(records, gapTolerance: .infinity) { record in
            requestedIDs.append(record.sessionID)
            return cover
        }
        XCTAssertEqual(requestedIDs, ["a"])
        XCTAssertEqual(try XCTUnwrap(groups.first).coverURL, cover)
        XCTAssertNil(ListeningSessionMerge.single(from: records[0]).coverURL)
    }

    func testWholeGroupDeleteContainsEverySessionAndSingleDeleteIsUnavailable() throws {
        let item = try group([rec("b", offset: 60), rec("a"), rec("c", offset: 120)])
        XCTAssertEqual(item.deletableSessionIDs, ["a", "b", "c"])
        XCTAssertNil(item.uniqueSessionID)
        XCTAssertFalse(item.isIndividuallyDeletable)
        XCTAssertEqual(item.entries[1].uniqueSessionID, "b", "子项删除使用会话标识而非标题/hash/编号")
    }

    func testSingleFactoryPreservesIndividualDelete() {
        let item = ListeningSessionMerge.single(from: rec("a"))
        XCTAssertEqual(item.uniqueSessionID, "a")
        XCTAssertEqual(item.deletableSessionIDs, ["a"])
        XCTAssertTrue(item.isIndividuallyDeletable)
    }

    func testMissingIDDisablesWholeGroupDeleteWithoutDroppingRecord() throws {
        let item = try group([rec("a"), rec(" \n", offset: 60)])
        XCTAssertNil(item.deletableSessionIDs)
        XCTAssertEqual(item.records.count, 2)
        XCTAssertEqual(item.entries[0].uniqueSessionID, "a")
        XCTAssertNil(item.entries[1].uniqueSessionID)
    }

    func testDuplicateSessionIDsDisableWholeGroupDelete() throws {
        let item = try group([rec("a"), rec("a", offset: 60)])
        XCTAssertNil(item.deletableSessionIDs)
        XCTAssertEqual(Set(item.entries.map(\.id)).count, 2)
        XCTAssertTrue(item.entries.allSatisfy { $0.uniqueSessionID == nil },
                      "重复 ID 不能通过某个展示行误删另一段记录")
    }

    func testValidEntryCanBeDeletedAlongsideAmbiguousRecords() throws {
        let item = try group([rec("a"), rec("a", offset: 60), rec("b", offset: 120)])
        XCTAssertNil(item.deletableSessionIDs)
        XCTAssertEqual(item.entries.map(\.uniqueSessionID), [nil, nil, "b"],
                       "异常组仍保留真实唯一子项的独立删除身份")
    }

    func testEqualStartTimeOrderIsStableAfterSourceRefresh() throws {
        let a = rec("a", hash: "hash-a")
        let b = rec("b", hash: "hash-b")
        let first = try group([b, a])
        let refreshed = try group([a, b])
        XCTAssertEqual(first, refreshed)
        XCTAssertEqual(first.id, "a")
        XCTAssertEqual(first.entries.map(\.trackNumber), [1, 2])
    }

    func testActiveSessionRefreshPreservesGroupAndEntryIdentity() throws {
        let initial = try group([rec("a", seconds: 10), rec("b", offset: 60, seconds: 20, hash: "hash-b")])
        let refreshed = try group([rec("b", offset: 60, endOffset: 120, seconds: 60, hash: "hash-b"),
                                   rec("a", seconds: 10)])
        XCTAssertEqual(initial.id, refreshed.id)
        XCTAssertEqual(initial.entries.map(\.id), refreshed.entries.map(\.id))
        XCTAssertEqual(initial.entries.map(\.trackNumber), refreshed.entries.map(\.trackNumber))
        XCTAssertEqual(refreshed.listenSeconds, 70)
    }

    func testChildDeletionRebuildsCountsAndPreservesOtherRecords() throws {
        let records = [rec("a"), rec("b", offset: 60, hash: "hash-b"), rec("c", offset: 120)]
        let removedID = try XCTUnwrap(try group(records).entries[1].uniqueSessionID)
        let refreshed = try group(records.filter { $0.sessionID != removedID })
        XCTAssertEqual(refreshed.records.map(\.sessionID), ["a", "c"])
        XCTAssertEqual(refreshed.trackCount, 1)
        XCTAssertEqual(refreshed.listenSeconds, 200)
        XCTAssertEqual(refreshed.deletableSessionIDs, ["a", "c"])
    }

    func testDescendingGroupOrderAndAscendingEntries() {
        let records = [rec("d", workID: 2, offset: 240), rec("b", offset: 60),
                       rec("c", workID: 2, offset: 180), rec("a")]
        let groups = ListeningSessionMerge.mergeAdjacent(records, gapTolerance: .infinity)
        XCTAssertEqual(groups.map(\.id), ["c", "a"])
        XCTAssertEqual(groups.map { $0.entries.map(\.id) }, [["c", "d"], ["a", "b"]])
    }
}
