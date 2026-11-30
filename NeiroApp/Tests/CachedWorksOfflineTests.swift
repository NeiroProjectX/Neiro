import XCTest
@testable import Neiro

/// 离线缓存与展柜特性的回归测试：选择状态机、元数据并集写入、按作品删除与写入代次。
/// 用临时目录隔离磁盘状态；元数据 store 走注入写入，避免污染真实 Application Support。
@MainActor
final class CachedWorksOfflineTests: XCTestCase {

    /// `tearDown` 是非隔离上下文，故收集盒声明为非隔离且由自身加锁保护。
    nonisolated(unsafe) private var tempRoots: [URL] = []

    override func tearDown() {
        let fm = FileManager.default
        for root in tempRoots { try? fm.removeItem(at: root) }
        tempRoots.removeAll()
        super.tearDown()
    }

    private func makeTempDir() throws -> URL {
        let base = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("NeiroCachedWorksOfflineTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        tempRoots.append(base)
        return base
    }

    private func makeAudioNode(hash: String, size: Int? = nil, duration: Double? = nil) throws -> TrackNode {
        try TrackNode(type: .audio, title: "01.mp3", hash: hash, size: size, duration: duration)
    }

    private func makeFolderNode(children: [TrackNode]) throws -> TrackNode {
        try TrackNode(type: .folder, title: "Disc 1", hash: nil, children: children)
    }

    // MARK: - 选择状态机

    func testToggleHashUpdatesSelection() {
        var state = WorkCacheSelectionState(workID: 100)
        state.toggle(hash: "100/1")
        XCTAssertTrue(state.isSelected(hash: "100/1"))
        XCTAssertEqual(state.selectedCount, 1)
        state.toggle(hash: "100/1")
        XCTAssertFalse(state.isSelected(hash: "100/1"))
        XCTAssertEqual(state.selectedCount, 0)
    }

    func testFolderToggleCascadesToDescendantAudio() throws {
        let audio1 = try makeAudioNode(hash: "100/1")
        let audio2 = try makeAudioNode(hash: "100/2")
        let folder = try makeFolderNode(children: [audio1, audio2])
        var state = WorkCacheSelectionState(workID: 100)

        state.toggle(node: folder)
        XCTAssertEqual(state.selectedCount, 2, "文件夹级联应选中其下全部音频")

        state.toggle(node: folder)
        XCTAssertEqual(state.selectedCount, 0, "再次级联应整体取消")
    }

    func testSelectionSurvivesAcrossDirectoriesAndBuildsKeys() throws {
        var state = WorkCacheSelectionState(workID: 100)
        state.toggle(node: try makeAudioNode(hash: "100/1"))
        state.toggle(node: try makeAudioNode(hash: "100/2"))
        // 目录切换只替换渲染集合，不调用 clear()，故跨分支选中保持。
        XCTAssertEqual(state.selectedCount, 2)
        let keys = state.selectedKeys()
        XCTAssertEqual(Set(keys.map(\.hash)), ["100/1", "100/2"])
        XCTAssertTrue(keys.allSatisfy { $0.workId == 100 })
    }

    func testSelectedTotalBytesSaturatesOnOverflow() throws {
        var state = WorkCacheSelectionState(workID: 100)
        state.toggle(node: try makeAudioNode(hash: "100/1", size: Int.max))
        state.toggle(node: try makeAudioNode(hash: "100/2", size: Int.max))
        XCTAssertEqual(state.selectedTotalBytes, Int64.max, "累加溢出应饱和而不是回绕为负数")
    }

    func testAudioNodeWithoutHashIsNotSelectable() throws {
        let node = try TrackNode(type: .audio, title: "01.mp3", hash: nil)
        var state = WorkCacheSelectionState(workID: 100)
        state.toggle(node: node)
        XCTAssertEqual(state.selectedCount, 0, "无 hash 的音轨无法构造缓存身份，不应可选中")
    }

    // MARK: - 元数据 store：恒取并集（防二次缓存抹掉既有记录）

    private func makeStore(root: URL) -> CachedWorkMetadataStore {
        let file = root.appendingPathComponent("cached_works_metadata_v1.json")
        return CachedWorkMetadataStore(fileManager: .default, rootURL: file, now: { Date() })
    }

    func testRecordTracksKeepsPreviouslyCachedTracks() throws {
        let root = try makeTempDir()
        let store = makeStore(root: root)
        let first = CachedTrackMetadata(hash: "100/1", title: "第一轨", size: 1_000)
        let second = CachedTrackMetadata(hash: "100/2", title: "第二轨", size: 2_000)

        store.recordTracks(workID: 100, sourceID: "RJ00000001", title: "作品",
                           circleName: "社团", coverURLString: "", tracks: [first, second])
        XCTAssertEqual(store.snapshot(for: 100)?.tracks.count, 2)

        // 二次只缓存第 3 轨：既有两轨的元数据必须保留，否则展柜看不到也无法回收。
        let third = CachedTrackMetadata(hash: "100/3", title: "第三轨", size: 3_000)
        store.recordTracks(workID: 100, sourceID: "RJ00000001", title: "作品",
                           circleName: "社团", coverURLString: "", tracks: [third])

        let tracks = try XCTUnwrap(store.snapshot(for: 100)?.tracks)
        XCTAssertEqual(Set(tracks.keys), ["100/1", "100/2", "100/3"])
    }

    func testRecordTracksRejectsMalformedHash() throws {
        let root = try makeTempDir()
        let store = makeStore(root: root)
        let good = CachedTrackMetadata(hash: "100/1", title: "有效", size: 1)
        let bad = CachedTrackMetadata(hash: "no-slash", title: "无效", size: 1)
        store.recordTracks(workID: 100, sourceID: "RJ00000001", title: "作品",
                           circleName: "社团", coverURLString: "", tracks: [good, bad])
        let tracks = try XCTUnwrap(store.snapshot(for: 100)?.tracks)
        XCTAssertEqual(Set(tracks.keys), ["100/1"], "非法 hash 不应进入快照")
    }

    func testRemoveTracksDropsSnapshotWhenEmpty() throws {
        let root = try makeTempDir()
        let store = makeStore(root: root)
        let track = CachedTrackMetadata(hash: "100/1", title: "唯一轨", size: 1)
        store.recordTracks(workID: 100, sourceID: "RJ00000001", title: "作品",
                           circleName: "社团", coverURLString: "", tracks: [track])
        store.removeTracks(workID: 100, hashes: ["100/1"])
        XCTAssertNil(store.snapshot(for: 100), "音轨清空后应移除快照，避免幽灵展柜条目")
    }

    func testRemoveWorkDropsOnlyTargetedWork() throws {
        let root = try makeTempDir()
        let store = makeStore(root: root)
        for id in [100, 200] {
            store.recordTracks(workID: id, sourceID: "RJ0000000\(id)", title: "作品\(id)",
                               circleName: "社团", coverURLString: "",
                               tracks: [CachedTrackMetadata(hash: "\(id)/1", title: "轨", size: 1)])
        }
        store.removeWork(workID: 100)
        XCTAssertNil(store.snapshot(for: 100))
        XCTAssertNotNil(store.snapshot(for: 200), "删除单部作品不应影响其他作品")
    }

    func testClearAllDropsEverySnapshot() throws {
        let root = try makeTempDir()
        let store = makeStore(root: root)
        for id in [100, 200] {
            store.recordTracks(workID: id, sourceID: "RJ0000000\(id)", title: "作品\(id)",
                               circleName: "社团", coverURLString: "",
                               tracks: [CachedTrackMetadata(hash: "\(id)/1", title: "轨", size: 1)])
        }
        XCTAssertEqual(store.allSnapshots().count, 2)
        store.clearAll()
        XCTAssertTrue(store.allSnapshots().isEmpty)
        XCTAssertNil(store.snapshot(for: 100))
    }

    func testSnapshotsOrderedByUpdatedAtDescending() throws {
        let root = try makeTempDir()
        let file = root.appendingPathComponent("cached_works_metadata_v1.json")
        var clock = Date(timeIntervalSince1970: 1_000)
        let store = CachedWorkMetadataStore(fileManager: .default, rootURL: file, now: { clock })
        for id in [100, 200, 300] {
            store.recordTracks(workID: id, sourceID: "RJ0000000\(id)", title: "作品\(id)",
                               circleName: "社团", coverURLString: "",
                               tracks: [CachedTrackMetadata(hash: "\(id)/1", title: "轨", size: 1)])
            clock = clock.addingTimeInterval(60)
        }
        XCTAssertEqual(store.allSnapshots().map(\.workID), [300, 200, 100],
                       "展柜按最近更新降序，最后缓存的排最前")
    }

    func testRecordTracksIgnoresNonPositiveWorkID() throws {
        let root = try makeTempDir()
        let store = makeStore(root: root)
        store.recordTracks(workID: 0, sourceID: "RJ0", title: "作品",
                           circleName: "社团", coverURLString: "",
                           tracks: [CachedTrackMetadata(hash: "0/1", title: "轨", size: 1)])
        XCTAssertTrue(store.allSnapshots().isEmpty)
    }

    func testUpsertMergesTracksAndKeepsCreatedAt() throws {
        let root = try makeTempDir()
        let store = makeStore(root: root)
        let first = CachedTrackMetadata(hash: "100/1", title: "第一轨", size: 1)
        store.recordTracks(workID: 100, sourceID: "RJ00000001", title: "作品",
                           circleName: "社团", coverURLString: "", tracks: [first])
        let createdAt = try XCTUnwrap(store.snapshot(for: 100)?.createdAt)

        let second = CachedTrackMetadata(hash: "100/2", title: "第二轨", size: 2)
        store.upsert(CachedWorkMetadataSnapshot(workID: 100, sourceID: "RJ00000001",
                                                title: "作品", circleName: "社团",
                                                coverURLString: "", tracks: ["100/2": second],
                                                createdAt: Date(), updatedAt: Date()))

        let snapshot = try XCTUnwrap(store.snapshot(for: 100))
        XCTAssertEqual(Set(snapshot.tracks.keys), ["100/1", "100/2"], "upsert 应合并而非替换")
        XCTAssertEqual(snapshot.createdAt, createdAt, "upsert 应保留既有 createdAt")
    }

    func testCorruptFileEntersReadOnlyWithoutOverwritingDisk() throws {
        let root = try makeTempDir()
        let file = root.appendingPathComponent("cached_works_metadata_v1.json")
        let corrupt = Data("{ this is not valid json".utf8)
        try corrupt.write(to: file)

        let store = makeStore(root: root)
        XCTAssertTrue(store.allSnapshots().isEmpty, "读不出的文件应回落为空表")
        XCTAssertNotNil(store.diagnostic, "只读降级必须记录可诊断原因")

        // 只读态写入只影响本次会话：不得覆写磁盘原文件，也不得跨会话存活。
        store.recordTracks(workID: 100, sourceID: "RJ00000001", title: "作品",
                           circleName: "社团", coverURLString: "",
                           tracks: [CachedTrackMetadata(hash: "100/1", title: "轨", size: 1)])
        XCTAssertEqual(try Data(contentsOf: file), corrupt, "只读降级下不得覆写磁盘原文件")

        let reloaded = makeStore(root: root)
        XCTAssertTrue(reloaded.allSnapshots().isEmpty, "只读态写入不得跨会话存活")
        XCTAssertNotNil(reloaded.diagnostic, "原文件仍不可读，重载后应保持只读降级")
    }

    // MARK: - 磁盘缓存：按作品删除与写入代次

    private func makeCache(root: URL) -> AudioDiskCache {
        AudioDiskCache.makeForTesting(rootURL: root, availabilityProvider: { 1_000_000_000 })
    }

    private func makeKey(_ workId: Int, _ file: Int) -> AudioCacheKey {
        AudioCacheKey(workId: workId, hash: "\(workId)/\(file)")!
    }

    func testClearWorkRemovesOnlyTargetedWork() throws {
        let root = try makeTempDir()
        let cache = makeCache(root: root)
        try cache._testWriteSyntheticEntry(key: makeKey(100, 1), contentLength: 1_000, lastAccessedAt: Date())
        try cache._testWriteSyntheticEntry(key: makeKey(100, 2), contentLength: 2_000, lastAccessedAt: Date())
        try cache._testWriteSyntheticEntry(key: makeKey(200, 1), contentLength: 4_000, lastAccessedAt: Date())

        let freed = try cache.clearWork(workId: 100)
        XCTAssertEqual(freed, 3_000, "应只释放目标作品的清单字节数")
        let remaining = try cache.listAllManifests()
        XCTAssertEqual(remaining.map(\.key.workId), [200], "其他作品的条目必须保留")
    }

    func testClearWorkAdvancesWriteEpoch() throws {
        let root = try makeTempDir()
        let cache = makeCache(root: root)
        try cache._testWriteSyntheticEntry(key: makeKey(100, 1), contentLength: 1_000, lastAccessedAt: Date())
        let before = cache.currentWriteEpoch()
        _ = try cache.clearWork(workId: 100)
        XCTAssertNotEqual(cache.currentWriteEpoch(), before,
                          "按作品删除必须推进代次，否则迟到写入会复活已删条目")
    }

    func testClearKeysAdvancesWriteEpochAndRejectsStaleWrite() throws {
        let root = try makeTempDir()
        let cache = makeCache(root: root)
        let key = makeKey(100, 1)
        try cache._testWriteSyntheticEntry(key: key, contentLength: 4, lastAccessedAt: Date())
        let staleEpoch = cache.currentWriteEpoch()

        _ = try cache.clearKeys([key])
        XCTAssertNil(try cache.manifest(for: key))

        let data = Data([0x01, 0x02])
        let range = ByteRange(lower: 0, upper: 1)!
        XCTAssertThrowsError(
            try cache.writeRange(key: key, contentLength: 4, range: range,
                                 data: data, expectedEpoch: staleEpoch)
        ) { error in
            XCTAssertEqual(error as? AudioDiskCacheError, .staleEpoch)
        }
    }

    func testClearKeysOnEmptyListIsNoOpAndKeepsEpoch() throws {
        let root = try makeTempDir()
        let cache = makeCache(root: root)
        let before = cache.currentWriteEpoch()
        XCTAssertEqual(try cache.clearKeys([]), 0)
        XCTAssertEqual(cache.currentWriteEpoch(), before, "空列表不应产生副作用")
    }

    // MARK: - 运行时保护引用计数

    func testProtectionRefCountRequiresMatchingRelease() throws {
        let root = try makeTempDir()
        let cache = makeCache(root: root)
        let suite = UserDefaults(suiteName: "NeiroProtectionRefCount-\(UUID().uuidString)")!
        let maintenance = AudioCacheMaintenance(cache: cache, settings: AudioCacheSettings(defaults: suite))
        let key = makeKey(100, 1)

        // 播放器与预取器各自持有一份引用：先释放的一方不得撤销保护。
        maintenance.markProtected(key)
        maintenance.markProtected(key)
        XCTAssertEqual(maintenance.protectionCount(for: key), 2)
        maintenance.unmarkProtected(key)
        XCTAssertTrue(maintenance.protectedKeys.contains(key), "仍有持方时保护不得撤销")
        maintenance.unmarkProtected(key)
        XCTAssertFalse(maintenance.protectedKeys.contains(key))
    }

    func testUnmarkWithoutMarkIsSafe() throws {
        let root = try makeTempDir()
        let cache = makeCache(root: root)
        let suite = UserDefaults(suiteName: "NeiroProtectionNoMark-\(UUID().uuidString)")!
        let maintenance = AudioCacheMaintenance(cache: cache, settings: AudioCacheSettings(defaults: suite))
        maintenance.unmarkProtected(makeKey(100, 1))
        XCTAssertTrue(maintenance.protectedKeys.isEmpty)
        XCTAssertEqual(maintenance.protectionCount(for: makeKey(100, 1)), 0)
    }
}
