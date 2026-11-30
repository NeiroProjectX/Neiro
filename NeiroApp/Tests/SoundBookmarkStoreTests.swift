import XCTest
@testable import Neiro

/// 声音打点与拾遗胶囊独立存储库测试。
@MainActor
final class SoundBookmarkStoreTests: XCTestCase {

    private var directory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NeiroBookmarkTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
        try super.tearDownWithError()
    }

    private func makeStore() -> SoundBookmarkStore {
        SoundBookmarkStore(directory: directory)
    }

    // MARK: - 基础 CRUD

    func testAddAndFetchBookmarks() {
        let store = makeStore()
        let b1 = SoundBookmark(workID: 100, sourceID: "RJ01", workTitle: "W1", trackHash: "100/1",
                               trackTitle: "T1", trackDuration: 600, startMs: 120_000, category: .climax)
        let b2 = SoundBookmark(workID: 100, sourceID: "RJ01", workTitle: "W1", trackHash: "100/1",
                               trackTitle: "T1", trackDuration: 600, startMs: 60_000, category: .prelude)
        XCTAssertTrue(store.add(b1))
        XCTAssertTrue(store.add(b2))

        let list = store.bookmarks(forWorkID: 100)
        XCTAssertEqual(list.count, 2)
        // 自动按开始毫秒升序排序
        XCTAssertEqual(list[0].startMs, 60_000)
        XCTAssertEqual(list[1].startMs, 120_000)

        // 重新加载验证落盘
        let reloaded = makeStore()
        XCTAssertEqual(reloaded.bookmarks(forWorkID: 100).count, 2)
    }

    func testRemoveBookmark() {
        let store = makeStore()
        let b = SoundBookmark(workID: 100, trackHash: "100/1", startMs: 50_000)
        _ = store.add(b)
        XCTAssertEqual(store.bookmarks.count, 1)

        store.remove(id: b.id)
        XCTAssertEqual(store.bookmarks.count, 0)
        XCTAssertEqual(makeStore().bookmarks.count, 0)
    }

    func testRemoveAllForWork() {
        let store = makeStore()
        _ = store.add(SoundBookmark(workID: 101, trackHash: "101/1", startMs: 10_000))
        _ = store.add(SoundBookmark(workID: 101, trackHash: "101/2", startMs: 20_000))
        _ = store.add(SoundBookmark(workID: 102, trackHash: "102/1", startMs: 30_000))

        store.removeAll(forWorkID: 101)
        XCTAssertEqual(store.bookmarks(forWorkID: 101).count, 0)
        XCTAssertEqual(store.bookmarks(forWorkID: 102).count, 1)
    }

    // MARK: - 胶囊专属逻辑

    func testCapsulesFilteredAndValidatedSlice() {
        let store = makeStore()
        let point = SoundBookmark(workID: 200, trackHash: "200/1", startMs: 10_000, endMs: nil)
        let capsule = SoundBookmark(workID: 200, trackHash: "200/1", trackDuration: 300,
                                    startMs: 10_000, endMs: 25_000) // 15s 区间
        _ = store.add(point)
        _ = store.add(capsule)

        XCTAssertFalse(point.isCapsule)
        XCTAssertTrue(capsule.isCapsule)
        XCTAssertEqual(capsule.lengthMs, 15_000)
        XCTAssertNotNil(capsule.validatedSlice)
        XCTAssertEqual(capsule.validatedSlice?.startMs, 10_000)
        XCTAssertEqual(capsule.validatedSlice?.endMs, 25_000)

        let capsules = store.capsules()
        XCTAssertEqual(capsules.count, 1)
        XCTAssertEqual(capsules.first?.id, capsule.id)
    }

    // MARK: - 隐私清理联动

    func testPrivacyClearingNotificationRemovesWorkBookmarks() {
        let store = makeStore()
        _ = store.add(SoundBookmark(workID: 301, trackHash: "301/1", startMs: 10_000))
        _ = store.add(SoundBookmark(workID: 302, trackHash: "302/1", startMs: 20_000))

        NotificationCenter.default.post(name: SoundBookmarkStore.clearedNotification,
                                        object: nil,
                                        userInfo: ["workID": 301])
        XCTAssertEqual(store.bookmarks(forWorkID: 301).count, 0)
        XCTAssertEqual(store.bookmarks(forWorkID: 302).count, 1)
    }

    func testPrivacyClearingNotificationClearsAllWhenNoWorkID() {
        let store = makeStore()
        _ = store.add(SoundBookmark(workID: 401, trackHash: "401/1", startMs: 10_000))
        _ = store.add(SoundBookmark(workID: 402, trackHash: "402/1", startMs: 20_000))

        NotificationCenter.default.post(name: SoundBookmarkStore.clearedNotification,
                                        object: nil,
                                        userInfo: nil)
        XCTAssertEqual(store.bookmarks.count, 0)
    }

    // MARK: - 门禁测试

    func testCanRecordOnlyMainSiteTracks() {
        let store = makeStore()
        let mainTrack = AudioTrack(id: "1-1/1", title: "T", streamUrl: "http://x",
                                   duration: 100, workId: 1, hash: "1/1", mediaRoute: .asmrOne)
        XCTAssertTrue(store.canRecord(track: mainTrack))

        let extRoute = ExternalMediaRoute(headers: [:], userAgent: "ua", supportsByteRangeCache: false,
                                          supportsAudioEffects: false, requiresPerPlaybackResolution: false)
        let extTrack = AudioTrack(id: "e-1", title: "T", streamUrl: "http://x",
                                  duration: 100, workId: 1, hash: "1/1", mediaRoute: .external(extRoute))
        XCTAssertFalse(store.canRecord(track: extTrack))
    }
}
