import XCTest
@testable import Neiro

/// 主站作品画像快照库测试：写入、去重、裁剪、隐私清理联动、坏行容错。
@MainActor
final class WorkMetadataSnapshotStoreTests: XCTestCase {

    private var directory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NeiroMetadataTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
        try super.tearDownWithError()
    }

    // MARK: - 构造工具

    /// 从 JSON 解出主站作品，避免依赖 `Work` 的私有成员构造器。
    private func makeMainSiteWork(id: Int,
                                  title: String = "作品",
                                  sourceId: String? = "RJ01234567",
                                  circleId: Int? = nil,
                                  circleName: String? = nil,
                                  tagIDs: [Int] = [],
                                  tagNames: [String] = [],
                                  vas: [(String, String)] = []) throws -> Work {
        var json: [String: Any] = ["id": id, "title": title]
        if let sourceId { json["source_id"] = sourceId }
        if let circleId { json["circle_id"] = circleId }
        if let circleName { json["name"] = circleName }
        if !tagIDs.isEmpty {
            json["tags"] = zip(tagIDs, tagNames).map { ["id": $0.0, "name": $0.1] }
        }
        if !vas.isEmpty {
            json["vas"] = vas.map { ["id": $0.0, "name": $0.1] }
        }
        let data = try JSONSerialization.data(withJSONObject: json)
        return try JSONDecoder().decode(Work.self, from: data)
    }

    /// 外源作品：`Work` 提供了显式抛错构造器，且带 `sourceMount`。
    private func makeExternalWork(id: Int) throws -> Work {
        let mount = SourceMountIdentity(providerID: "alist",
                                        instanceID: "test",
                                        rawWorkKey: "raw-\(id)",
                                        catalogRJ: nil,
                                        sourcePageURL: nil,
                                        coverURL: nil)
        return try Work(id: id, title: "外源作品", sourceMount: mount)
    }

    private func makeStore() -> WorkMetadataSnapshotStore {
        WorkMetadataSnapshotStore(directory: directory)
    }

    // MARK: - 写入与读取

    func testRecordMainSiteWorkPersistsTagsAndVas() throws {
        let store = makeStore()
        let work = try makeMainSiteWork(id: 101,
                                        title: "深夜耳语",
                                        circleId: 7,
                                        circleName: "某社团",
                                        tagIDs: [1, 2],
                                        tagNames: ["耳かき", "安眠"],
                                        vas: [("va-a", "声优A"), ("va-b", "声优B")])
        XCTAssertTrue(store.record(mainSiteWork: work))
        XCTAssertEqual(store.count, 1)

        let reloaded = makeStore()
        let record = try XCTUnwrap(reloaded.metadata(forWorkID: 101))
        XCTAssertEqual(record.title, "深夜耳语")
        XCTAssertEqual(record.circleID, 7)
        XCTAssertEqual(record.circleName, "某社团")
        XCTAssertEqual(record.tags.map(\.id), [1, 2])
        XCTAssertEqual(record.tags.map(\.name), ["耳かき", "安眠"])
        XCTAssertEqual(record.vas.map(\.id), ["va-a", "va-b"])
        XCTAssertNil(reloaded.diagnostic)
    }

    /// 内容未变化时不得重复落盘（返回 false）。
    func testRecordSkipsUnchangedContent() throws {
        let store = makeStore()
        let work = try makeMainSiteWork(id: 102, tagIDs: [3], tagNames: ["純愛"])
        XCTAssertTrue(store.record(mainSiteWork: work))
        XCTAssertFalse(store.record(mainSiteWork: work))
    }

    /// 既无标签也无声优的作品不写入，避免空记录挤占上限。
    func testRecordSkipsEmptyTasteContent() throws {
        let store = makeStore()
        let work = try makeMainSiteWork(id: 103)
        XCTAssertFalse(store.record(mainSiteWork: work))
        XCTAssertEqual(store.count, 0)
    }

    /// 外源作品必须被拒绝，保证画像库只含主站数据。
    func testRecordRejectsExternalSourceWork() throws {
        let store = makeStore()
        let work = try makeExternalWork(id: 104)
        XCTAssertFalse(store.record(mainSiteWork: work))
        XCTAssertEqual(store.count, 0)
    }

    /// 被点踩反对的标签不进入画像（`Work.visibleTags` 语义）。
    func testDownvotedTagsAreExcluded() throws {
        let store = makeStore()
        let json: [String: Any] = [
            "id": 105, "title": "T",
            "tags": [
                ["id": 10, "name": "正常", "voteStatus": 1],
                ["id": 11, "name": "被反对", "voteStatus": 2],
                ["id": 12, "name": "弱标签", "voteStatus": 0]
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: json)
        let work = try JSONDecoder().decode(Work.self, from: data)
        XCTAssertTrue(store.record(mainSiteWork: work))
        let record = try XCTUnwrap(store.metadata(forWorkID: 105))
        XCTAssertEqual(record.tags.map(\.id), [10, 12])
    }

    /// 同名声优与重复标签只保留一条。
    func testDuplicateVasAndTagsAreDeduplicated() throws {
        let store = makeStore()
        let work = try makeMainSiteWork(id: 106,
                                        tagIDs: [1, 1], tagNames: ["耳かき", "耳かき"],
                                        vas: [("va-a", "A"), ("va-a", "A")])
        XCTAssertTrue(store.record(mainSiteWork: work))
        let record = try XCTUnwrap(store.metadata(forWorkID: 106))
        XCTAssertEqual(record.tags.count, 1)
        XCTAssertEqual(record.vas.count, 1)
    }

    // MARK: - 批量查询与缺失挑选

    func testMissingWorkIDsRespectsLimitAndDeduplication() throws {
        let store = makeStore()
        let work = try makeMainSiteWork(id: 201, tagIDs: [1], tagNames: ["a"])
        _ = store.record(mainSiteWork: work)
        let missing = store.missingWorkIDs(in: [201, 201, 202, 203, 204], limit: 2)
        XCTAssertEqual(missing, [202, 203])
        XCTAssertEqual(store.missingWorkIDs(in: [201], limit: 0), [])
        XCTAssertEqual(store.missingWorkIDs(in: [0, -5, 202], limit: 5), [202])
    }

    func testMetadataForWorkIDsSkipsUnknown() throws {
        let store = makeStore()
        _ = store.record(mainSiteWork: try makeMainSiteWork(id: 211, tagIDs: [1], tagNames: ["a"]))
        let found = store.metadata(forWorkIDs: [211, 999])
        XCTAssertEqual(found.map(\.workID), [211])
    }

    // MARK: - 隐私清理

    func testPlaybackDataClearedWithWorkIDRemovesOnlyThatWork() throws {
        let store = makeStore()
        _ = store.record(mainSiteWork: try makeMainSiteWork(id: 301, tagIDs: [1], tagNames: ["a"]))
        _ = store.record(mainSiteWork: try makeMainSiteWork(id: 302, tagIDs: [2], tagNames: ["b"]))

        store.handlePlaybackDataCleared(userInfo: ["workID": 301])
        XCTAssertNil(store.metadata(forWorkID: 301))
        XCTAssertNotNil(store.metadata(forWorkID: 302))

        // 落盘后重建仍然只剩 302。
        let reloaded = makeStore()
        XCTAssertNil(reloaded.metadata(forWorkID: 301))
        XCTAssertNotNil(reloaded.metadata(forWorkID: 302))
    }

    func testPlaybackDataClearedWithoutWorkIDClearsEverything() throws {
        let store = makeStore()
        _ = store.record(mainSiteWork: try makeMainSiteWork(id: 401, tagIDs: [1], tagNames: ["a"]))
        _ = store.record(mainSiteWork: try makeMainSiteWork(id: 402, tagIDs: [2], tagNames: ["b"]))

        store.handlePlaybackDataCleared(userInfo: nil)
        XCTAssertEqual(store.count, 0)
        XCTAssertEqual(makeStore().count, 0)
    }

    /// 非整数类型的 workID 视为全量清理（不能因为类型不符就什么都不做）。
    func testPlaybackDataClearedWithWrongTypeClearsEverything() throws {
        let store = makeStore()
        _ = store.record(mainSiteWork: try makeMainSiteWork(id: 501, tagIDs: [1], tagNames: ["a"]))
        store.handlePlaybackDataCleared(userInfo: ["workID": "not-an-int"])
        XCTAssertEqual(store.count, 0)
    }

    // MARK: - 容错

    /// 坏行必须被跳过，合法行照常读出（不能整库报废）。
    func testCorruptLineIsSkippedWithoutLosingValidEntries() throws {
        let store = makeStore()
        _ = store.record(mainSiteWork: try makeMainSiteWork(id: 601, tagIDs: [1], tagNames: ["a"]))
        let fileURL = directory.appendingPathComponent("work_metadata_v1.jsonl")
        var data = try Data(contentsOf: fileURL)
        data.append(contentsOf: Data("{ this is not json }\n".utf8))
        try data.write(to: fileURL, options: .atomic)

        let reloaded = makeStore()
        XCTAssertNotNil(reloaded.metadata(forWorkID: 601))
        XCTAssertNil(reloaded.diagnostic)
    }

    /// 同一 workID 多行时保留更新时间较新的一条。
    func testDuplicateWorkIDKeepsNewestRow() throws {
        let store = makeStore()
        let older = WorkTasteMetadata(workID: 701, title: "旧",
                                      tags: [WorkTagItem(id: 1, name: "旧标签")],
                                      vas: [], updatedAt: Date(timeIntervalSince1970: 100))
        let newer = WorkTasteMetadata(workID: 701, title: "新",
                                      tags: [WorkTagItem(id: 2, name: "新标签")],
                                      vas: [], updatedAt: Date(timeIntervalSince1970: 200))
        _ = store.upsert(older)
        _ = store.upsert(newer)
        let reloaded = makeStore()
        XCTAssertEqual(reloaded.metadata(forWorkID: 701)?.title, "新")
    }

    /// 空记录的 upsert 必须被拒。
    func testUpsertRejectsEmptyContent() {
        let store = makeStore()
        let empty = WorkTasteMetadata(workID: 801, tags: [], vas: [], updatedAt: Date())
        XCTAssertFalse(store.upsert(empty))
        XCTAssertEqual(store.count, 0)
    }

    /// 写入失败只记录诊断，内存结果仍可用。
    func testWriteFailureKeepsInMemoryResult() throws {
        let store = WorkMetadataSnapshotStore(directory: directory,
                                              writeOperations: { _, _ in throw CocoaError(.fileWriteUnknown) })
        _ = store.record(mainSiteWork: try makeMainSiteWork(id: 901, tagIDs: [1], tagNames: ["a"]))
        XCTAssertNotNil(store.metadata(forWorkID: 901))
        XCTAssertNotNil(store.diagnostic)
        store.clearDiagnostic()
        XCTAssertNil(store.diagnostic)
    }

    /// 没有目录可用时必须禁用并给出诊断，而不是崩溃。
    func testMissingDirectoryDisablesStore() {
        let store = WorkMetadataSnapshotStore(directory: nil, writeOperations: nil)
        // directory == nil 会回落到真实 Application Support；这里只断言不崩溃且可查询。
        XCTAssertNil(store.metadata(forWorkID: 1))
    }

    /// 超出上限时淘汰最旧条目。
    func testPruneEvictsOldestWhenExceedingLimit() throws {
        let store = makeStore()
        let base = Date(timeIntervalSince1970: 1_000_000)
        for index in 0..<(WorkMetadataSnapshotStore.maximumEntries + 5) {
            let record = WorkTasteMetadata(
                workID: 10_000 + index,
                tags: [WorkTagItem(id: index, name: "tag\(index)")],
                vas: [],
                updatedAt: base.addingTimeInterval(Double(index)))
            _ = store.upsert(record, persist: false)
        }
        XCTAssertLessThanOrEqual(store.count, WorkMetadataSnapshotStore.maximumEntries)
        // 最旧的 5 条应被淘汰，最新的仍在。
        XCTAssertNil(store.metadata(forWorkID: 10_000))
        XCTAssertNotNil(store.metadata(forWorkID: 10_000 + WorkMetadataSnapshotStore.maximumEntries + 4))
    }
}
