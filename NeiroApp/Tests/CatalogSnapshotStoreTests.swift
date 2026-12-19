import XCTest
@testable import Neiro

@MainActor
final class CatalogSnapshotStoreTests: XCTestCase {
    nonisolated(unsafe) private var tempDirs: [URL] = []

    override func tearDown() {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("NeiroCatalogSnapshotTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        tempDirs.append(url)
        return url
    }

    func testHomeDirectoryAndDetailSnapshotsPersistAndPurgeDeletedWork() async throws {
        let dir = try makeTempDir()
        var currentTime = Date(timeIntervalSince1970: 1_797_600_000)
        let store = CatalogSnapshotStore(directoryURL: dir, maxAgeSeconds: 3_600, now: { currentTime })

        let work1 = try JSONDecoder().decode(Work.self, from: Data(#"{"id":101,"title":"作品A","sourceId":"RJ000101"}"#.utf8))
        let work2 = try JSONDecoder().decode(Work.self, from: Data(#"{"id":102,"title":"作品B","sourceId":"RJ000102"}"#.utf8))
        let response = WorksResponse(
            works: [work1, work2],
            pagination: Pagination(currentPage: 1, pageSize: 20, totalCount: 2)
        )
        let homeKey = CatalogSnapshotStore.HomeFeedKey(
            scopeKey: "selfhosted:srv1",
            feedRawValue: HomeFeed.latest.rawValue,
            orderRawValue: WorkOrder.createdAt.rawValue,
            sortRawValue: WorkSort.desc.rawValue,
            subtitleOnly: false,
            page: 1,
            pageSize: 20
        )
        store.saveHomeSnapshot(response, for: homeKey)

        // 随机与本地页签不允许入盘。
        let randomKey = CatalogSnapshotStore.HomeFeedKey(
            scopeKey: "official:guest",
            feedRawValue: HomeFeed.latest.rawValue,
            orderRawValue: WorkOrder.random.rawValue,
            sortRawValue: WorkSort.desc.rawValue,
            subtitleOnly: false,
            page: 1,
            pageSize: 20
        )
        store.saveHomeSnapshot(response, for: randomKey)

        let dirEntry = SelfHostedDirectoryEntry(
            type: .audio,
            name: "01.mp3",
            path: "SUZU/01.mp3",
            hash: "tg/1",
            workId: nil,
            size: 1024,
            duration: 120,
            formatHint: "mp3",
            mediaStreamUrl: "/api/media/stream/1/2"
        )
        let dirResponse = SelfHostedDirectoryResponse(
            path: "SUZU",
            label: "声优",
            items: [dirEntry],
            pagination: Pagination(currentPage: 1, pageSize: 60, totalCount: 1)
        )
        let dirKey = CatalogSnapshotStore.DirectoryKey(
            scopeKey: "selfhosted:srv1",
            path: "SUZU",
            page: 1,
            pageSize: 60
        )
        store.saveDirectorySnapshot(dirResponse, for: dirKey)

        let trackNode = try TrackNode(type: .audio, title: "01.mp3", hash: "101/1")
        let detailKey = CatalogSnapshotStore.WorkDetailKey(scopeKey: "selfhosted:srv1", workID: 101)
        store.saveWorkDetailSnapshot(work: work1, tracks: [trackNode], for: detailKey)

        await store.flushNow()

        let reloaded = CatalogSnapshotStore(directoryURL: dir, maxAgeSeconds: 3_600, now: { currentTime })
        XCTAssertEqual(reloaded.homeSnapshot(for: homeKey)?.works.map(\.id), [101, 102])
        XCTAssertNil(reloaded.homeSnapshot(for: randomKey))
        XCTAssertEqual(reloaded.directorySnapshot(for: dirKey)?.items.first?.name, "01.mp3")
        XCTAssertEqual(reloaded.workDetailSnapshot(for: detailKey)?.tracks.count, 1)

        // 404/410 移除作品时须同时清理详情与首页列表快照中的残留记录。
        reloaded.removeWorkSnapshots(workID: 101, scopeKey: "selfhosted:srv1")
        XCTAssertNil(reloaded.workDetailSnapshot(for: detailKey))
        let filteredHome = reloaded.homeSnapshot(for: homeKey)
        XCTAssertEqual(filteredHome?.works.map(\.id), [102])
        XCTAssertEqual(filteredHome?.pagination.totalCount, 1)

        // 超过有效期后自动过期。
        currentTime = currentTime.addingTimeInterval(3_601)
        XCTAssertNil(reloaded.homeSnapshot(for: homeKey))
        XCTAssertNil(reloaded.directorySnapshot(for: dirKey))
    }

    func testOfficialClusterMirrorsNormalizeToSameSnapshotScopeKey() throws {
        let policy = EndpointRoutingPolicy()
        let clientOfficial = APIClient(baseURL: URL(string: "https://api.asmr.one")!, policy: policy)
        let clientMirror = APIClient(baseURL: URL(string: "https://api.asmr-200.com")!)
        let customHostClient = APIClient(baseURL: URL(string: "https://mock-test.example")!)

        // 确保未激活自建覆盖时主站镜像归一化一致，自定义域名仍保持独立作用域。
        if !SelfHostedServerStore.shared.isSelfHostedActive {
            XCTAssertEqual(
                CatalogSnapshotStore.scopeKey(for: clientOfficial, accountKey: "acc1"),
                CatalogSnapshotStore.scopeKey(for: clientMirror, accountKey: "acc1")
            )
            XCTAssertNotEqual(
                CatalogSnapshotStore.scopeKey(for: clientOfficial, accountKey: "acc1"),
                CatalogSnapshotStore.scopeKey(for: customHostClient, accountKey: "acc1")
            )
        }
    }
}
