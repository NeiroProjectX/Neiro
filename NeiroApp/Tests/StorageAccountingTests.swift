import XCTest
@testable import Neiro

/// 存储分类测量、清理复核、取消与并发单飞测试。
/// 服务相关方法单独隔离到 MainActor；同步 tearDown 用锁保护临时目录清理。
final class StorageAccountingTests: XCTestCase {

    // MARK: - 测试夹具

    private var tempRoots: [URL] = []
    private let tempRootsLock = NSLock()

    override func tearDown() {
        // 临时目录记录由锁保护，清理保持同步。
        let fm = FileManager.default
        tempRootsLock.lock()
        let roots = tempRoots
        tempRoots.removeAll()
        tempRootsLock.unlock()
        for root in roots { try? fm.removeItem(at: root) }
    }

    /// 创建唯一临时根目录，tearDown 自动清理。
    private func makeTempDir(prefix: String = "P7") throws -> URL {
        let base = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("NeiroP7Tests-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        tempRootsLock.lock()
        tempRoots.append(base)
        tempRootsLock.unlock()
        return base
    }

    private func writeFile(at url: URL, size: Int) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = Data(repeating: 0xAA, count: size)
        try data.write(to: url, options: .atomic)
    }

    private func makePaths(root: URL) -> StoragePaths {
        StoragePaths(
            imageCache: root.appendingPathComponent("images", isDirectory: true),
            audioCache: root.appendingPathComponent("audio", isDirectory: true),
            temporaryFiles: root.appendingPathComponent("tmp", isDirectory: true),
            avatarUserData: root.appendingPathComponent("avatars", isDirectory: true),
            subtitleUserData: SubtitleLibraryPaths.directory(in: root))
    }

    /// 构造固定时钟（返回固定 Date），确定性 measuredAt。
    private func fixedClock(_ date: Date = Date(timeIntervalSince1970: 1_700_000_000)) -> (@Sendable () -> Date) {
        { date }
    }

    /// 构造递增时钟（每次调用 +1s），用于 single-flight / 新任务判定。
    private func incrementingClock() -> (@Sendable () -> Date) {
        let counter = CounterClock()
        return { counter.next() }
    }

    private func storeResolver(storeURL: URL) -> (@Sendable () -> URL?) {
        { storeURL }
    }

    /// 注入路径、时钟与清理接口；未指定测量器时使用生产分类排除规则。
    @MainActor
    private func makeService(paths: StoragePaths,
                             storeURL: URL,
                             clearing: ImageCacheClearing = MockImageCacheClearing(),
                             audioClearing: AudioCacheClearing? = nil,
                             clock: @escaping @Sendable () -> Date,
                             measureDirectory: DirectoryMeasurer? = nil) -> StorageAccountingService {
        let dir: DirectoryMeasurer = measureDirectory ?? { url, category in
            try await StorageAccountingService.defaultMeasureDirectory(at: url, category: category)
        }
        return StorageAccountingService(
            paths: paths,
            swiftDataStoreURLResolver: storeResolver(storeURL: storeURL),
            imageCacheClearing: clearing,
            audioCacheClearing: audioClearing,
            now: clock,
            measureDirectory: dir)
    }

    /// 等待条件成立（确定性门闩辅助）：超时 throw 明确错误中止调用路径，不静默继续。
    /// condition 为 async 闭包，支持跨 actor 属性查询。
    private func waitForCondition(timeout: TimeInterval = 2,
                                  _ condition: @escaping @Sendable () async -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        throw TestTimeoutError("条件等待超时（\(timeout)s）")
    }

    private func measuredAt(of outcome: ScanOutcome) -> Date? {
        switch outcome {
        case .success(let s): return s.measuredAt
        case .partial(let s): return s.measuredAt
        case .cancelled: return nil
        }
    }

    // MARK: - 合同纯函数：aggregate / categoryRatio

    func testAggregateCompleteSumsKnownBytes() {
        let snap = StorageSnapshot(
            measuredAt: Date(timeIntervalSince1970: 0),
            measurements: [
                .imageCache: .value(100),
                .audioCache: .missing,
                .temporaryFiles: .value(200),
                .avatarUserData: .value(300),
                .swiftDataHistory: .value(400),
                .subtitleUserData: .value(500)
            ])
        let total = snap.aggregate()
        XCTAssertEqual(total.knownBytes, 100 + 200 + 300 + 400 + 500)
        XCTAssertEqual(total.completeness, .complete)
    }

    func testAggregatePartialExcludesFailedBytes() {
        let snap = StorageSnapshot(
            measuredAt: Date(timeIntervalSince1970: 0),
            measurements: [
                .imageCache: .value(100),
                .audioCache: .missing,
                .temporaryFiles: .failed("err"),
                .avatarUserData: .value(300),
                .swiftDataHistory: .value(400),
                .subtitleUserData: .value(500)
            ])
        let total = snap.aggregate()
        XCTAssertEqual(total.knownBytes, 100 + 300 + 400 + 500)
        XCTAssertEqual(total.completeness, .partial)
    }

    func testAggregateMissingCountsZeroButComplete() {
        let snap = StorageSnapshot(
            measuredAt: Date(timeIntervalSince1970: 0),
            measurements: [
                .imageCache: .missing,
                .audioCache: .missing,
                .temporaryFiles: .value(0),
                .avatarUserData: .missing,
                .swiftDataHistory: .missing,
                .subtitleUserData: .missing
            ])
        let total = snap.aggregate()
        XCTAssertEqual(total.knownBytes, 0)
        XCTAssertEqual(total.completeness, .complete)
    }

    func testAggregateMissingKeyTreatedAsFailedPartial() {
        let snap = StorageSnapshot(
            measuredAt: Date(timeIntervalSince1970: 0),
            measurements: [
                .imageCache: .value(100),
                .temporaryFiles: .value(200),
                .avatarUserData: .value(300)
            ])
        let total = snap.aggregate()
        XCTAssertEqual(total.knownBytes, 100 + 200 + 300)
        XCTAssertEqual(total.completeness, .partial)
    }

    func testAggregateWithoutSubtitleMeasurementIsPartial() {
        let snapshot = StorageSnapshot(measuredAt: Date(timeIntervalSince1970: 0), measurements: [
            .imageCache: .value(100), .audioCache: .missing, .temporaryFiles: .missing,
            .avatarUserData: .missing, .swiftDataHistory: .missing
        ])
        XCTAssertEqual(snapshot.aggregate(), ManagedTotal(knownBytes: 100, completeness: .partial))
        XCTAssertNil(snapshot.categoryRatio(.imageCache))
    }

    func testAggregateOverflowClampsToMaxAndPartial() {
        let snap = StorageSnapshot(
            measuredAt: Date(timeIntervalSince1970: 0),
            measurements: [
                .imageCache: .value(Int64.max),
                .audioCache: .missing,
                .temporaryFiles: .value(1),
                .avatarUserData: .missing,
                .swiftDataHistory: .missing,
                .subtitleUserData: .missing
            ])
        let total = snap.aggregate()
        XCTAssertEqual(total.knownBytes, Int64.max)
        XCTAssertEqual(total.completeness, .partial)
    }

    func testCategoryRatioCompleteAndKnownBytesPositive() throws {
        let snap = StorageSnapshot(
            measuredAt: Date(timeIntervalSince1970: 0),
            measurements: [
                .imageCache: .value(100),
                .audioCache: .value(0),
                .temporaryFiles: .value(300),
                .avatarUserData: .missing,
                .swiftDataHistory: .value(600),
                .subtitleUserData: .value(1000)
            ])
        XCTAssertEqual(try XCTUnwrap(snap.categoryRatio(.imageCache)), 0.05, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(snap.categoryRatio(.temporaryFiles)), 0.15, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(snap.categoryRatio(.swiftDataHistory)), 0.3, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(snap.categoryRatio(.audioCache)), 0.0, accuracy: 1e-9)
        XCTAssertNil(snap.categoryRatio(.avatarUserData))
        XCTAssertEqual(try XCTUnwrap(snap.categoryRatio(.subtitleUserData)), 0.5, accuracy: 1e-9)
    }

    func testCategoryRatioNilWhenPartial() {
        let snap = StorageSnapshot(
            measuredAt: Date(timeIntervalSince1970: 0),
            measurements: [
                .imageCache: .value(100),
                .audioCache: .missing,
                .temporaryFiles: .failed("err"),
                .avatarUserData: .value(300),
                .swiftDataHistory: .value(400),
                .subtitleUserData: .missing
            ])
        XCTAssertNil(snap.categoryRatio(.imageCache))
        XCTAssertNil(snap.categoryRatio(.temporaryFiles))
    }

    func testCategoryRatioNilWhenKnownBytesZero() {
        let snap = StorageSnapshot(
            measuredAt: Date(timeIntervalSince1970: 0),
            measurements: [
                .imageCache: .missing,
                .audioCache: .missing,
                .temporaryFiles: .value(0),
                .avatarUserData: .missing,
                .swiftDataHistory: .missing,
                .subtitleUserData: .missing
            ])
        XCTAssertNil(snap.categoryRatio(.imageCache))
    }

    // MARK: - audioCache 类别与清理 seam

    /// 图片与音频缓存可清理；未注入临时清理接口时，临时文件与持久数据只读。
    @MainActor
    func testAudioCacheClearability() throws {
        let root = try makeTempDir()
        let paths = makePaths(root: root)
        let storeURL = root.appendingPathComponent("default.store", isDirectory: false)
        let service = makeService(paths: paths, storeURL: storeURL, clock: fixedClock())
        XCTAssertEqual(service.clearability(of: .audioCache), .clearable, "audioCache 可清")
        XCTAssertEqual(service.clearability(of: .imageCache), .clearable, "imageCache 可清")
        XCTAssertEqual(service.clearability(of: .temporaryFiles), .readOnly)
        XCTAssertEqual(service.clearability(of: .avatarUserData), .readOnly)
        XCTAssertEqual(service.clearability(of: .swiftDataHistory), .readOnly)
        XCTAssertEqual(service.clearability(of: .subtitleUserData), .readOnly)
    }

    /// clear(.audioCache) 无 seam 时抛 `ClearError.coordination`，不得返回伪 `.cleared(0)`。
    @MainActor
    func testClearAudioCacheNoSeamThrowsCoordination() async throws {
        let root = try makeTempDir()
        let paths = makePaths(root: root)
        let storeURL = root.appendingPathComponent("default.store", isDirectory: false)
        let service = makeService(paths: paths, storeURL: storeURL, clock: fixedClock())
        do {
            let result = try await service.clear(category: .audioCache)
            XCTFail("无 seam 应抛 coordination，实际返回：\(result)")
        } catch let error as ClearError {
            XCTAssertEqual(error, .coordination, "无 seam 抛 coordination")
        } catch {
            XCTFail("应抛 ClearError.coordination，实际：\(error)")
        }
        // 缺少清理接口抛错后，屏障必须释放，后续 refresh 仍可启动。
        let outcome = await service.refresh()
        switch outcome {
        case .success, .partial:
            break
        case .cancelled:
            XCTFail("无 seam clear 不应设 barrier 阻 barr refresh")
        }
    }

    /// clear(.audioCache) 有 seam 且重扫确认 0 → .cleared(bytes)。
    /// 计量走 seam.currentCachedBytes，不依赖稀疏文件 size。
    @MainActor
    func testClearAudioCacheSeamSuccessReturnsCleared() async throws {
        let root = try makeTempDir()
        let audioDir = root.appendingPathComponent("audio", isDirectory: true)
        let paths = makePaths(root: root)
        let storeURL = root.appendingPathComponent("default.store", isDirectory: false)
        // cachedBytesReturn=0：clear 后重扫 audioCache = seam.currentCachedBytes() = 0 → .value(0)。
        let mock = MockAudioCacheClearer(clearedBytesReturn: 2048, cachedBytesReturn: 0, rootURL: audioDir)
        let service = makeService(paths: paths, storeURL: storeURL, audioClearing: mock, clock: fixedClock())
        let result = try await service.clear(category: .audioCache)
        guard case .cleared(let bytes) = result else {
            return XCTFail("应返回 .cleared，实际：\(result)")
        }
        XCTAssertEqual(bytes, 2048, "返回 seam 报告的清除字节")
        let callCount = await mock.clearAllCallCount
        XCTAssertEqual(callCount, 1, "seam 调用一次")
    }

    /// clear(.audioCache) 重扫 nonzero（seam 报 cachedBytes 非 0）→ 抛 coordination（不信任自报）。
    @MainActor
    func testClearAudioCacheSeamRescanNonzeroThrowsCoordination() async throws {
        let root = try makeTempDir()
        let audioDir = root.appendingPathComponent("audio", isDirectory: true)
        let paths = makePaths(root: root)
        let storeURL = root.appendingPathComponent("default.store", isDirectory: false)
        // mock 报告清了 1024 但 currentCachedBytes 仍 1024 → 重扫 .value(1024) 非 0 → coordination
        let mock = MockAudioCacheClearer(clearedBytesReturn: 1024, cachedBytesReturn: 1024,
                                         rootURL: audioDir, actuallyDelete: false)
        let service = makeService(paths: paths, storeURL: storeURL, audioClearing: mock, clock: fixedClock())
        do {
            _ = try await service.clear(category: .audioCache)
            XCTFail("重扫非 0 应抛 coordination")
        } catch let error as ClearError {
            XCTAssertEqual(error, .coordination, "重扫非 0 抛 coordination")
        } catch {
            XCTFail("应抛 ClearError.coordination，实际：\(error)")
        }
    }

    /// clear(.audioCache) seam throw → 抛 io 且强制重扫。
    @MainActor
    func testClearAudioCacheSeamThrowsMapsToIO() async throws {
        let root = try makeTempDir()
        let audioDir = root.appendingPathComponent("audio", isDirectory: true)
        let paths = makePaths(root: root)
        let storeURL = root.appendingPathComponent("default.store", isDirectory: false)
        let mock = MockAudioCacheClearer(shouldThrow: true, rootURL: audioDir)
        let service = makeService(paths: paths, storeURL: storeURL, audioClearing: mock, clock: fixedClock())
        do {
            _ = try await service.clear(category: .audioCache)
            XCTFail("seam throw 应抛 io")
        } catch let error as ClearError {
            XCTAssertEqual(error, .io, "seam throw 映射 io")
        } catch {
            XCTFail("应抛 ClearError.io，实际：\(error)")
        }
        // barrier 已收口（失败路径也幂等 finish），refresh 可启动
        let outcome = await service.refresh()
        if case .cancelled = outcome { XCTFail("seam throw 后 barrier 应已释放") }
    }

    /// 同时请求图片与音频清理，各自结果和复核不得互相覆盖。
    /// 最终快照两类均为零。
    @MainActor
    func testImageAndAudioClearDoNotPolluteEachOther() async throws {
        let root = try makeTempDir()
        let audioDir = root.appendingPathComponent("audio", isDirectory: true)
        let imageDir = root.appendingPathComponent("images", isDirectory: true)
        // 预建空目录，使 image forcedRescan 重扫得 .value(0)。
        try FileManager.default.createDirectory(at: imageDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)
        let paths = makePaths(root: root)
        let storeURL = root.appendingPathComponent("default.store", isDirectory: false)
        let imgMock = MockImageCacheClearing(clearedBytesReturn: 500)
        // audioMock cachedBytesReturn=0：clear 后重扫 audioCache = 0 → .value(0) → cleared(300)。
        let audioMock = MockAudioCacheClearer(clearedBytesReturn: 300, cachedBytesReturn: 0, rootURL: audioDir)
        let service = makeService(paths: paths, storeURL: storeURL,
                                   clearing: imgMock, audioClearing: audioMock, clock: fixedClock())
        async let imgResult = service.clear(category: .imageCache)
        async let audioResult = service.clear(category: .audioCache)
        let (img, aud) = try await (imgResult, audioResult)
        guard case .cleared(let imgBytes) = img else { return XCTFail("image 应 .cleared，实际：\(img)") }
        guard case .cleared(let audBytes) = aud else { return XCTFail("audio 应 .cleared，实际：\(aud)") }
        XCTAssertEqual(imgBytes, 500, "image 结果不被 audio 污染")
        XCTAssertEqual(audBytes, 300, "audio 结果不被 image 污染")
        // 最终 snapshot 两类均复核为 0（per-category token 各自 apply 生效）。
        let snap = await service.lastSuccessfulSnapshot
        if case .value(let imgV) = snap?.measurements[.imageCache] {
            XCTAssertEqual(imgV, 0, "image 最终 snapshot 为 0")
        } else {
            XCTFail("image 最终 snapshot 应 .value(0)，实际：\(String(describing: snap?.measurements[.imageCache]))")
        }
        if case .value(let audV) = snap?.measurements[.audioCache] {
            XCTAssertEqual(audV, 0, "audio 最终 snapshot 为 0")
        } else {
            XCTFail("audio 最终 snapshot 应 .value(0)，实际：\(String(describing: snap?.measurements[.audioCache]))")
        }
    }

    /// 图片清理挂起时，音频清理须等待；释放后才运行，最终快照两类均为零。
    @MainActor
    func testCrossCategoryClearsSerializeNotConcurrent() async throws {
        let root = try makeTempDir()
        let audioDir = root.appendingPathComponent("audio", isDirectory: true)
        let imageDir = root.appendingPathComponent("images", isDirectory: true)
        try FileManager.default.createDirectory(at: imageDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)
        let paths = makePaths(root: root)
        let storeURL = root.appendingPathComponent("default.store", isDirectory: false)
        // image clear 挂起式 mock：clearAll 挂起直到 releaseClearAll()。
        let imgMock = HangableImageCacheClearing(clearedBytesReturn: 500)
        // audio mock 计数调用：cachedBytesReturn=0 使重扫 .value(0)。
        let audioMock = MockAudioCacheClearer(clearedBytesReturn: 300, cachedBytesReturn: 0, rootURL: audioDir)
        let service = makeService(paths: paths, storeURL: storeURL,
                                   clearing: imgMock, audioClearing: audioMock, clock: fixedClock())
        // 1. 启动 image clear（owner，挂起在 clearAll）。
        async let imgResult: ClearResult = try service.clear(category: .imageCache)
        try await waitForCondition { imgMock.isClearAllStarted && imgMock.isContinuationRegistered }
        // 2. 启动 audio clear：须排队等待 image 完成（跨类别串行门闓）。
        async let audioResult: ClearResult = try service.clear(category: .audioCache)
        // 给 audio 一点时间，验证它未并发运行（clearAllCallCount 仍为 0）。
        try await Task.sleep(nanoseconds: 50_000_000)
        let audioCallsWhileImageHanging = await audioMock.clearAllCallCount
        XCTAssertEqual(audioCallsWhileImageHanging, 0,
                       "image clear 进行中时 audio clear 须等待，不并发调用 clearAll")
        // 3. 释放 image clear → image 完成，门闓释放，audio 成为 owner 运行。
        imgMock.releaseClearAll()
        let (img, aud) = try await (imgResult, audioResult)
        guard case .cleared(let imgBytes) = img else { return XCTFail("image 应 .cleared，实际：\(img)") }
        guard case .cleared(let audBytes) = aud else { return XCTFail("audio 应 .cleared，实际：\(aud)") }
        XCTAssertEqual(imgBytes, 500)
        XCTAssertEqual(audBytes, 300)
        // audio clear 最终运行了一次。
        let audioCallsFinal = await audioMock.clearAllCallCount
        XCTAssertEqual(audioCallsFinal, 1, "image 释放后 audio clear 运行一次")
        // 最终 snapshot 两类均 .value(0)（串行下无交错覆盖）。
        let snap = await service.lastSuccessfulSnapshot
        if case .value(let imgV) = snap?.measurements[.imageCache] {
            XCTAssertEqual(imgV, 0)
        } else {
            XCTFail("image 最终 snapshot 应 .value(0)")
        }
        if case .value(let audV) = snap?.measurements[.audioCache] {
            XCTAssertEqual(audV, 0)
        } else {
            XCTFail("audio 最终 snapshot 应 .value(0)")
        }
    }

    /// StoragePaths.audioCache 为 nil 时扫描返回 .failed → partial（路径不可用语义保留）。
    @MainActor
    func testAudioCacheNilPathScansFailed() async throws {
        let root = try makeTempDir()
        let paths = StoragePaths(
            imageCache: root.appendingPathComponent("images", isDirectory: true),
            audioCache: nil,
            temporaryFiles: root.appendingPathComponent("tmp", isDirectory: true),
            avatarUserData: root.appendingPathComponent("avatars", isDirectory: true),
            subtitleUserData: SubtitleLibraryPaths.directory(in: root))
        let storeURL = root.appendingPathComponent("default.store", isDirectory: false)
        let service = makeService(paths: paths, storeURL: storeURL, clock: fixedClock())
        let outcome = await service.refresh()
        guard case .partial(let snap) = outcome else {
            return XCTFail("audioCache nil 路径应 .partial，实际：\(outcome)")
        }
        if case .failed = snap.measurements[.audioCache] {
        } else {
            XCTFail("audioCache 路径 nil 应为 .failed，实际：\(String(describing: snap.measurements[.audioCache]))")
        }
    }

    // MARK: - 音频缓存计量

    /// 生产路径解析：audioCache = Caches/neiro/audio（非 nil）。
    @MainActor
    func testProductionAudioCachePathIsCachesNeiroAudio() {
        let caches = URL(fileURLWithPath: "/Caches")
        let paths = StorageAccountingService.resolveProductionPaths(cachesURL: caches, appSupportURL: nil)
        XCTAssertEqual(paths.audioCache?.path,
                       caches.appendingPathComponent("neiro/audio", isDirectory: true).path,
                       "生产 audioCache 路径 = Caches/neiro/audio")
        XCTAssertNotNil(paths.imageCache, "imageCache 仍绑定")
    }

    /// 无 seam + 目录不存在 → .missing（真实 0，不创建）。
    func testAudioCacheNoSeamMissingDirReturnsMissing() async throws {
        let root = try makeTempDir()
        let audioDir = root.appendingPathComponent("audio", isDirectory: true)  // 不创建
        let m = try await StorageAccountingService.unreliableAudioCacheMeasurement(at: audioDir)
        XCTAssertEqual(m, .missing, "无 seam + 目录不存在 → .missing")
    }

    /// 无 seam + 路径 nil → .failed（路径不可用）。
    func testAudioCacheNoSeamNilPathReturnsFailed() async throws {
        let m = try await StorageAccountingService.unreliableAudioCacheMeasurement(at: nil)
        if case .failed = m {
        } else {
            XCTFail("无 seam + nil 路径应 .failed，实际：\(m)")
        }
    }

    /// 无 seam + 目录存在 → .failed（无法可靠计量稀疏文件，不按 size 伪精确）。
    func testAudioCacheNoSeamDirExistsReturnsFailed() async throws {
        let root = try makeTempDir()
        let audioDir = root.appendingPathComponent("audio", isDirectory: true)
        try FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)
        let m = try await StorageAccountingService.unreliableAudioCacheMeasurement(at: audioDir)
        if case .failed = m {
        } else {
            XCTFail("无 seam + 目录存在应 .failed，实际：\(m)")
        }
    }

    /// 文件长度为 4MB、接口报告已缓存 1MB 时应显示 1MB，避免按稀疏文件长度计量。
    @MainActor
    func testAudioCacheSeamReturnsCachedBytesNotFileSize() async throws {
        let root = try makeTempDir()
        let audioDir = root.appendingPathComponent("audio", isDirectory: true)
        // 使用 4MB 文件配合较小的已缓存量，区分文件长度与清单统计。
        try writeFile(at: audioDir.appendingPathComponent("shards/ab").appendingPathComponent("stem.audio"), size: 4 * 1024 * 1024)
        let paths = makePaths(root: root)
        let storeURL = root.appendingPathComponent("default.store", isDirectory: false)
        // 接口报告已缓存 1MB。
        let mock = MockAudioCacheClearer(cachedBytesReturn: 1 * 1024 * 1024, rootURL: audioDir, actuallyDelete: false)
        let service = makeService(paths: paths, storeURL: storeURL, audioClearing: mock, clock: fixedClock())
        let outcome = await service.refresh()
        guard case .success(let snap) = outcome else {
            return XCTFail("应 .success，实际：\(outcome)")
        }
        guard case .value(let bytes) = snap.measurements[.audioCache] else {
            return XCTFail("audioCache 应 .value，实际：\(String(describing: snap.measurements[.audioCache]))")
        }
        XCTAssertEqual(bytes, 1 * 1024 * 1024, "走 seam cachedBytes=1MB，不取文件 size 4MB")
    }

    /// seam.currentCachedBytes throw → .failed（不静默漏计）。
    @MainActor
    func testAudioCacheSeamThrowMapsFailed() async throws {
        let root = try makeTempDir()
        let audioDir = root.appendingPathComponent("audio", isDirectory: true)
        try FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)
        let paths = makePaths(root: root)
        let storeURL = root.appendingPathComponent("default.store", isDirectory: false)
        let mock = MockAudioCacheClearer(cachedBytesShouldThrow: true, rootURL: audioDir, actuallyDelete: false)
        let service = makeService(paths: paths, storeURL: storeURL, audioClearing: mock, clock: fixedClock())
        let outcome = await service.refresh()
        guard case .partial(let snap) = outcome else {
            return XCTFail("seam throw 应 .partial，实际：\(outcome)")
        }
        if case .failed = snap.measurements[.audioCache] {
        } else {
            XCTFail("seam throw 应 .failed，实际：\(String(describing: snap.measurements[.audioCache]))")
        }
    }

    /// 接口返回饱和值 Int64.max 时不应回绕为负数。
    @MainActor
    func testAudioCacheSeamMaxValueNotWraparound() async throws {
        let root = try makeTempDir()
        let audioDir = root.appendingPathComponent("audio", isDirectory: true)
        try FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)
        let paths = makePaths(root: root)
        let storeURL = root.appendingPathComponent("default.store", isDirectory: false)
        let mock = MockAudioCacheClearer(cachedBytesReturn: Int64.max, rootURL: audioDir, actuallyDelete: false)
        let service = makeService(paths: paths, storeURL: storeURL, audioClearing: mock, clock: fixedClock())
        let outcome = await service.refresh()
        guard case .success(let snap) = outcome else {
            return XCTFail("应 .success，实际：\(outcome)")
        }
        guard case .value(let bytes) = snap.measurements[.audioCache] else {
            return XCTFail("audioCache 应 .value，实际：\(String(describing: snap.measurements[.audioCache]))")
        }
        XCTAssertEqual(bytes, Int64.max, "饱和值不回绕")
    }

    /// 音频与图片路径互斥（不同子目录）。
    @MainActor
    func testAudioAndImagePathsMutuallyExclusive() {
        let caches = URL(fileURLWithPath: "/Caches")
        let paths = StorageAccountingService.resolveProductionPaths(cachesURL: caches, appSupportURL: nil)
        let imgPath = paths.imageCache?.path ?? ""
        let audioPath = paths.audioCache?.path ?? ""
        XCTAssertNotEqual(imgPath, audioPath, "image/audio 路径不同")
        XCTAssertTrue(imgPath.contains("images"), "image 路径含 images")
        XCTAssertTrue(audioPath.contains("audio"), "audio 路径含 audio")
    }

    // MARK: - 默认测量：递归扫描 / 两级子目录 / .cache_version 不计入 / 隐藏文件

    func testDefaultMeasureDirectoryRecursiveTwoLevelBytes() async throws {
        let root = try makeTempDir()
        let images = root.appendingPathComponent("images", isDirectory: true)
        try writeFile(at: images.appendingPathComponent("ab/abcdef").appendingPathComponent("img1"), size: 1024)
        try writeFile(at: images.appendingPathComponent("cd/cdef01").appendingPathComponent("img2"), size: 2048)
        let m = try await StorageAccountingService.defaultMeasureDirectory(at: images, category: .imageCache)
        XCTAssertEqual(m, .value(1024 + 2048))
    }

    func testDefaultMeasureDirectoryExcludesCacheVersion() async throws {
        let root = try makeTempDir()
        let images = root.appendingPathComponent("images", isDirectory: true)
        try writeFile(at: images.appendingPathComponent("ab/abcdef").appendingPathComponent("img1"), size: 512)
        try "v6_main_cover_for_lists".write(
            to: images.appendingPathComponent(".cache_version"),
            atomically: true, encoding: .utf8)
        let m = try await StorageAccountingService.defaultMeasureDirectory(at: images, category: .imageCache)
        XCTAssertEqual(m, .value(512))
    }

    func testDefaultMeasureDirectoryMissingWhenAbsent() async throws {
        let root = try makeTempDir()
        let absent = root.appendingPathComponent("nope", isDirectory: true)
        let m = try await StorageAccountingService.defaultMeasureDirectory(at: absent, category: .imageCache)
        XCTAssertEqual(m, .missing)
        XCTAssertFalse(FileManager.default.fileExists(atPath: absent.path))
    }

    func testDefaultMeasureDirectoryEmptyDirIsValueZero() async throws {
        let root = try makeTempDir()
        let empty = root.appendingPathComponent("empty", isDirectory: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        let m = try await StorageAccountingService.defaultMeasureDirectory(at: empty, category: .imageCache)
        XCTAssertEqual(m, .value(0))
    }

    func testHiddenFilesCountedInTempAndAvatar() async throws {
        let root = try makeTempDir()
        let tmp = root.appendingPathComponent("tmp", isDirectory: true)
        let avatars = root.appendingPathComponent("avatars", isDirectory: true)
        try writeFile(at: tmp.appendingPathComponent("visible.tmp"), size: 100)
        try writeFile(at: tmp.appendingPathComponent(".hidden.tmp"), size: 50)
        try writeFile(at: avatars.appendingPathComponent("visible.jpg"), size: 200)
        try writeFile(at: avatars.appendingPathComponent(".hidden.jpg"), size: 70)
        let mTmp = try await StorageAccountingService.defaultMeasureDirectory(at: tmp, category: .temporaryFiles)
        XCTAssertEqual(mTmp, .value(150))
        let mAvatar = try await StorageAccountingService.defaultMeasureDirectory(at: avatars, category: .avatarUserData)
        XCTAssertEqual(mAvatar, .value(270))
        let images = root.appendingPathComponent("images", isDirectory: true)
        try FileManager.default.createDirectory(at: images, withIntermediateDirectories: true)
        try writeFile(at: images.appendingPathComponent("ab/cd").appendingPathComponent("img"), size: 300)
        try "v6".write(to: images.appendingPathComponent(".cache_version"), atomically: true, encoding: .utf8)
        let mImg = try await StorageAccountingService.defaultMeasureDirectory(at: images, category: .imageCache)
        XCTAssertEqual(mImg, .value(300))
    }

    // MARK: - SwiftData 测量

    func testDefaultMeasureSwiftDataSumsStoreAndSidecars() async throws {
        let root = try makeTempDir()
        let store = root.appendingPathComponent("default.store", isDirectory: false)
        try writeFile(at: store, size: 1000)
        try writeFile(at: URL(fileURLWithPath: store.path + "-wal"), size: 500)
        try writeFile(at: URL(fileURLWithPath: store.path + "-shm"), size: 200)
        let resolver: @Sendable () -> URL? = { store }
        let m = try await StorageAccountingService.defaultMeasureSwiftData(resolver)
        XCTAssertEqual(m, .value(1000 + 500 + 200))
    }

    func testDefaultMeasureSwiftDataOnlyStoreNoSidecarsIsValue() async throws {
        let root = try makeTempDir()
        let store = root.appendingPathComponent("default.store", isDirectory: false)
        try writeFile(at: store, size: 4096)
        let resolver: @Sendable () -> URL? = { store }
        let m = try await StorageAccountingService.defaultMeasureSwiftData(resolver)
        XCTAssertEqual(m, .value(4096))
    }

    func testDefaultMeasureSwiftDataFailedWhenResolverNil() async throws {
        let m = try await StorageAccountingService.defaultMeasureSwiftData({ nil })
        if case .failed = m { } else { XCTFail("resolver nil 应为 .failed，实际：\(m)") }
    }

    func testDefaultMeasureSwiftDataMissingWhenNoFiles() async throws {
        let root = try makeTempDir()
        let store = root.appendingPathComponent("default.store", isDirectory: false)
        let resolver: @Sendable () -> URL? = { store }
        let m = try await StorageAccountingService.defaultMeasureSwiftData(resolver)
        XCTAssertEqual(m, .missing)
    }

    func testDefaultMeasureSwiftDataSumsMultiAccountScopedStores() async throws {
        let root = try makeTempDir()
        let accountDB = AccountStorageScope.playbackStoreURL(forAccountKey: "alice", base: root)!
        let guestDB = AccountStorageScope.playbackStoreURL(forAccountKey: nil, base: root)!
        try writeFile(at: accountDB, size: 2048)
        try writeFile(at: URL(fileURLWithPath: accountDB.path + "-wal"), size: 512)
        try writeFile(at: guestDB, size: 1024)
        let defaultRoot = root.appendingPathComponent("default.store", isDirectory: false)
        let m = try await StorageAccountingService.defaultMeasureSwiftData({ defaultRoot })
        XCTAssertEqual(m, .value(2048 + 512 + 1024))
    }

    // MARK: - 服务：refresh / single-flight / 取消 / lastSuccessfulSnapshot

    @MainActor
    func testRefreshSuccessUpdatesLastSuccessfulSnapshot() async throws {
        let root = try makeTempDir()
        let images = root.appendingPathComponent("images", isDirectory: true)
        try writeFile(at: images.appendingPathComponent("ab/abcdef/img"), size: 800)
        let paths = makePaths(root: root)
        let storeURL = root.appendingPathComponent("default.store", isDirectory: false)
        let service = makeService(paths: paths, storeURL: storeURL, clock: fixedClock())
        let outcome = await service.refresh()
        guard case .success(let snap) = outcome else {
            return XCTFail("期望 .success，实际：\(outcome)")
        }
        let stored = await service.lastSuccessfulSnapshot
        XCTAssertEqual(stored, snap)
        XCTAssertEqual(snap.measurements[.imageCache], .value(800))
    }

    @MainActor
    func testSubtitleMissingDirectoryIsZeroWithoutCreatingUserData() async throws {
        let root = try makeTempDir()
        let paths = makePaths(root: root)
        let subtitles = try XCTUnwrap(paths.subtitleUserData)
        let service = makeService(paths: paths, storeURL: root.appendingPathComponent("default.store"),
                                  clock: fixedClock())
        let outcome = await service.refresh()
        guard case .success(let snapshot) = outcome else {
            return XCTFail("尚未导入字幕时应完整计量为零，实际：\(outcome)")
        }
        XCTAssertEqual(snapshot.measurements[.subtitleUserData], .missing)
        XCTAssertEqual(Set(snapshot.measurements.keys), Set(StorageCategory.allCases))
        XCTAssertFalse(FileManager.default.fileExists(atPath: subtitles.path))
    }

    @MainActor
    func testLegacyStoragePathsKeepUnconfiguredSubtitleMeasurementUnknown() async throws {
        let root = try makeTempDir()
        let configured = makePaths(root: root)
        let paths = StoragePaths(imageCache: configured.imageCache, audioCache: configured.audioCache,
                                 temporaryFiles: configured.temporaryFiles, avatarUserData: configured.avatarUserData)
        let service = makeService(paths: paths, storeURL: root.appendingPathComponent("default.store"),
                                  clock: fixedClock())
        let outcome = await service.refresh()
        guard case .partial(let snapshot) = outcome,
              case .failed = snapshot.measurements[.subtitleUserData] else {
            return XCTFail("旧调用未配置字幕路径时必须显示未知，不能漏计成完整总量")
        }
        XCTAssertEqual(Set(snapshot.measurements.keys), Set(StorageCategory.allCases))
    }

    @MainActor
    func testRefreshPartialDoesNotOverwriteLastSuccessful() async throws {
        let root = try makeTempDir()
        let paths = makePaths(root: root)
        let storeURL = root.appendingPathComponent("default.store", isDirectory: false)
        let failingDir: DirectoryMeasurer = { _, _ in .failed("注入失败") }
        let service = makeService(paths: paths, storeURL: storeURL, clock: fixedClock(),
                                  measureDirectory: failingDir)
        let outcome = await service.refresh()
        guard case .partial = outcome else {
            return XCTFail("期望 .partial，实际：\(outcome)")
        }
        let stored = await service.lastSuccessfulSnapshot
        XCTAssertNil(stored)
    }

    @MainActor
    func testSuccessThenPartialKeepsLastSuccessful() async throws {
        let root = try makeTempDir()
        let paths = makePaths(root: root)
        let storeURL = root.appendingPathComponent("default.store", isDirectory: false)
        let seq = SequencedMeasurer(successThreshold: 4)
        let measurer: DirectoryMeasurer = { url, cat in await seq.measure(url, cat) }
        let service = makeService(paths: paths, storeURL: storeURL, clock: fixedClock(),
                                  measureDirectory: measurer)
        let outcomeA = await service.refresh()
        guard case .success(let snapA) = outcomeA else {
            return XCTFail("第1次应 .success，实际：\(outcomeA)")
        }
        let storedA = await service.lastSuccessfulSnapshot
        XCTAssertEqual(storedA, snapA)
        let outcomeB = await service.refresh()
        guard case .partial = outcomeB else {
            return XCTFail("第2次应 .partial，实际：\(outcomeB)")
        }
        let storedB = await service.lastSuccessfulSnapshot
        XCTAssertEqual(storedB, snapA)
    }

    @MainActor
    func testRefreshSingleFlightReusesOneScan() async throws {
        let root = try makeTempDir()
        let paths = makePaths(root: root)
        let storeURL = root.appendingPathComponent("default.store", isDirectory: false)
        let service = makeService(paths: paths, storeURL: storeURL, clock: incrementingClock())
        async let a = service.refresh()
        async let b = service.refresh()
        let (outcomeA, outcomeB) = await (a, b)
        let mA = measuredAt(of: outcomeA)
        let mB = measuredAt(of: outcomeB)
        XCTAssertNotNil(mA)
        XCTAssertEqual(mA, mB, "single-flight 应复用同一任务，measuredAt 相同")
    }

    @MainActor
    func testCancelReturnsCancelledStrongAssertion() async throws {
        let hang = CooperativeHangMeasurer()
        let measurer: DirectoryMeasurer = { url, cat in await hang.measure(url, cat) }
        let root = try makeTempDir()
        let paths = makePaths(root: root)
        let storeURL = root.appendingPathComponent("default.store", isDirectory: false)
        let service = makeService(paths: paths, storeURL: storeURL, clock: fixedClock(),
                                  measureDirectory: measurer)
        async let slowOutcome: ScanOutcome = service.refresh()
        try await waitForCondition { hang.callCountValue >= 1 }
        service.cancel()
        let outcome = await slowOutcome
        guard case .cancelled = outcome else {
            return XCTFail("期望 .cancelled，实际：\(outcome)")
        }
        let stored = await service.lastSuccessfulSnapshot
        XCTAssertNil(stored)
    }

    @MainActor
    func testCancelledOutcomeHasNoMeasuredAtStrongAssertion() async throws {
        let hang = CooperativeHangMeasurer()
        let measurer: DirectoryMeasurer = { url, cat in await hang.measure(url, cat) }
        let root = try makeTempDir()
        let paths = makePaths(root: root)
        let storeURL = root.appendingPathComponent("default.store", isDirectory: false)
        let service = makeService(paths: paths, storeURL: storeURL, clock: fixedClock(),
                                  measureDirectory: measurer)
        async let slowOutcome: ScanOutcome = service.refresh()
        try await waitForCondition { hang.callCountValue >= 1 }
        service.cancel()
        let outcome = await slowOutcome
        guard case .cancelled = outcome else {
            return XCTFail("期望 .cancelled，实际：\(outcome)")
        }
        XCTAssertNil(measuredAt(of: outcome))
    }

    // MARK: - 竞态：旧 generation / clear barrier

    @MainActor
    func testOldGenerationRefreshCallerReceivesCancelled() async throws {
        // 旧 generation refresh 调用方最终收到 .cancelled（不收到旧 success/partial）
        let gate = LateSuccessMeasurer()
        let measurer: DirectoryMeasurer = { url, cat in await gate.measure(url, cat) }
        let root = try makeTempDir()
        let paths = makePaths(root: root)
        let storeURL = root.appendingPathComponent("default.store", isDirectory: false)
        let service = makeService(paths: paths, storeURL: storeURL, clock: fixedClock(),
                                  measureDirectory: measurer)
        async let inFlight: ScanOutcome = service.refresh()
        try await waitForCondition { gate.callCountValue >= 1 && gate.isRegistered }
        // clear 使旧 generation 失效并复核（gate 第2次返回 .value(0)）
        let result = try await service.clear(category: .imageCache)
        guard case .cleared = result else {
            return XCTFail("期望 .cleared，实际：\(result)")
        }
        // release 旧 task：其 measurer 返回 .value(100)，但 generation 失效 → 调用方收 .cancelled
        gate.release()
        let oldOutcome = await inFlight
        guard case .cancelled = oldOutcome else {
            return XCTFail("旧 generation 调用方应收到 .cancelled，实际：\(oldOutcome)")
        }
        let stored = await service.lastSuccessfulSnapshot
        XCTAssertEqual(stored?.measurements[.imageCache], .value(0),
                       "应保留清理复核新快照 .value(0)，不被旧 .value(100) 覆盖")
    }

    @MainActor
    func testCancelThenRefreshStartsNewScanNotReuseCancelled() async throws {
        let gate = LateSuccessMeasurer()
        let measurer: DirectoryMeasurer = { url, cat in await gate.measure(url, cat) }
        let root = try makeTempDir()
        let paths = makePaths(root: root)
        let storeURL = root.appendingPathComponent("default.store", isDirectory: false)
        let service = makeService(paths: paths, storeURL: storeURL, clock: fixedClock(),
                                  measureDirectory: measurer)
        async let inFlight: ScanOutcome = service.refresh()
        try await waitForCondition { gate.callCountValue >= 1 && gate.isRegistered }
        service.cancel()
        // cancel 后 refresh：inflight=nil → 启动新 task（gate 第2次 .value(0)）→ .success
        let outcome = await service.refresh()
        guard case .success(let snap) = outcome else {
            return XCTFail("cancel 后 refresh 应启动新扫描 .success，实际：\(outcome)")
        }
        XCTAssertEqual(snap.measurements[.imageCache], .value(0))
        gate.release()
        let oldOutcome = await inFlight
        guard case .cancelled = oldOutcome else {
            return XCTFail("旧 cancelled task 调用方应收到 .cancelled，实际：\(oldOutcome)")
        }
        let stored = await service.lastSuccessfulSnapshot
        XCTAssertEqual(stored?.measurements[.imageCache], .value(0))
    }

    @MainActor
    func testClearDuringInflightExternalRefreshReturnsCancelled() async throws {
        // clear 期间外部 refresh 不返回中间态，最终与清理复核一致
        let gate = LateSuccessMeasurer()
        let measurer: DirectoryMeasurer = { url, cat in await gate.measure(url, cat) }
        let clearing = HangableImageCacheClearing(clearedBytesReturn: 0)
        let root = try makeTempDir()
        let paths = makePaths(root: root)
        let storeURL = root.appendingPathComponent("default.store", isDirectory: false)
        let service = makeService(paths: paths, storeURL: storeURL, clearing: clearing,
                                  clock: fixedClock(), measureDirectory: measurer)
        async let inFlight: ScanOutcome = service.refresh()
        try await waitForCondition { gate.callCountValue >= 1 && gate.isRegistered }
        // clear 开始：invalidate（cancel A，inflight=nil）→ isClearing=true → await clearAll（挂起）
        async let clearResult: ClearResult = try service.clear(category: .imageCache)
        try await waitForCondition { await clearing.isClearAllStarted }
        // 此时 isClearing=true，外部 refresh 应被拒绝返回 .cancelled（不启动普通扫描、不产生中间态）
        async let external: ScanOutcome = service.refresh()
        let externalOutcome = await external
        guard case .cancelled = externalOutcome else {
            return XCTFail("clear 期间外部 refresh 应 .cancelled，实际：\(externalOutcome)")
        }
        // release clearAll：clear 继续 forcedRescan（gate 第2次 .value(0)）→ .cleared
        await clearing.releaseClearAll()
        let r = try await clearResult
        guard case .cleared = r else {
            return XCTFail("期望 .cleared，实际：\(r)")
        }
        gate.release()
        let oldOutcome = await inFlight
        guard case .cancelled = oldOutcome else {
            return XCTFail("旧 in-flight 应 .cancelled，实际：\(oldOutcome)")
        }
        let stored = await service.lastSuccessfulSnapshot
        XCTAssertEqual(stored?.measurements[.imageCache], .value(0),
                       "最终快照应与清理复核一致 .value(0)")
    }

    @MainActor
    func testClearVerificationImageCacheNonZeroThrowsCoordination() async throws {
        // clear 复核 imageCache 非0 → throw .coordination
        // mock clearAllCoordinated 假装清理（返回 100）但 measurer 复核仍 .value(100)
        let fixedValue: DirectoryMeasurer = { _, _ in .value(100) }
        let mock = MockImageCacheClearing(clearedBytesReturn: 100)
        let root = try makeTempDir()
        let paths = makePaths(root: root)
        let storeURL = root.appendingPathComponent("default.store", isDirectory: false)
        let service = makeService(paths: paths, storeURL: storeURL, clearing: mock,
                                  clock: fixedClock(), measureDirectory: fixedValue)
        do {
            _ = try await service.clear(category: .imageCache)
            XCTFail("复核 imageCache 非0 应 throw .coordination")
        } catch ClearError.coordination {
        } catch {
            return XCTFail("应 throw ClearError.coordination，实际：\(error)")
        }
    }

    @MainActor
    func testClearVerificationImageCacheFailedThrowsCoordination() async throws {
        // clear 复核 imageCache .failed → throw .coordination
        let failedImg: DirectoryMeasurer = { _, cat in
            cat == .imageCache ? .failed("复核失败") : .value(0)
        }
        let mock = MockImageCacheClearing(clearedBytesReturn: 0)
        let root = try makeTempDir()
        let paths = makePaths(root: root)
        let storeURL = root.appendingPathComponent("default.store", isDirectory: false)
        let service = makeService(paths: paths, storeURL: storeURL, clearing: mock,
                                  clock: fixedClock(), measureDirectory: failedImg)
        do {
            _ = try await service.clear(category: .imageCache)
            XCTFail("复核 imageCache .failed 应 throw .coordination")
        } catch ClearError.coordination {
        } catch {
            return XCTFail("应 throw ClearError.coordination，实际：\(error)")
        }
    }

    // 清理失败也须真实复核；其他类别失败产生 partial 时，图片的零值仍应提交到 currentSnapshot。
    @MainActor
    func testClearFailureForcedRescanExecutes() async throws {
        let root = try makeTempDir()
        let paths = makePaths(root: root)
        let storeURL = root.appendingPathComponent("default.store", isDirectory: false)
        let mock = MockImageCacheClearing(shouldThrow: true)
        let counter = CountingMeasurer()
        let measurer: DirectoryMeasurer = { url, cat in
            _ = await counter.measure(url, cat)
            return cat == .imageCache ? .value(0) : .failed("其他类别失败")
        }
        let service = makeService(paths: paths, storeURL: storeURL, clearing: mock,
                                  clock: fixedClock(), measureDirectory: measurer)
        let scansBefore = counter.callCountValue
        do {
            _ = try await service.clear(category: .imageCache)
            XCTFail("清理失败应 throw ClearError")
        } catch ClearError.io {
        } catch {
            return XCTFail("应 throw ClearError.io，实际：\(error)")
        }
        let clearCount = await mock.clearAllCallCount
        XCTAssertEqual(clearCount, 1)
        // 复核必须调用测量器，而非仅更新状态。
        let scansAfter = counter.callCountValue
        XCTAssertTrue(scansAfter - scansBefore >= 4,
                      "clear 失败后 forcedRescan 应真实执行扫描（计数增加 ≥4），before=\(scansBefore) after=\(scansAfter)")
        // partial 也更新 currentSnapshot：imageCache 具体测量为 .value(0)
        let current = service.currentSnapshot
        XCTAssertNotNil(current, "forcedRescan .partial 应更新 currentSnapshot")
        XCTAssertEqual(current?.measurements[.imageCache], .value(0),
                       "partial forcedRescan 应反映 imageCache=0")
        // 失败后状态恢复——refresh 可用（返回 .partial 因其他类别 .failed，非 .cancelled）
        let recoverOutcome = await service.refresh()
        guard case .partial = recoverOutcome else {
            return XCTFail("clear 失败后 refresh 应可用（.partial），实际：\(recoverOutcome)")
        }
    }

    // MARK: - 复用者/创建者一致

    // A 创建扫描、B 复用 A；随后 cancel/clear 失效，A 和 B 都须收 .cancelled。
    @MainActor
    func testReuserAndCreatorBothReceiveCancelledAfterCancel() async throws {
        let gate = LateSuccessMeasurer()
        let measurer: DirectoryMeasurer = { url, cat in await gate.measure(url, cat) }
        let reuserGate = ReuserGate()
        let root = try makeTempDir()
        let paths = makePaths(root: root)
        let storeURL = root.appendingPathComponent("default.store", isDirectory: false)
        let service = makeService(paths: paths, storeURL: storeURL, clock: fixedClock(),
                                  measureDirectory: measurer)
        service.onReuserSuspended = { await reuserGate.arrived() }
        async let a: ScanOutcome = service.refresh()  // 创建者 A，hang 在 gate
        try await waitForCondition { gate.callCountValue >= 1 && gate.isRegistered }
        async let b: ScanOutcome = service.refresh()  // 复用者 B，await existing.value
        // 确定性门闩：等 B 已进入 await existing.value（onReuserSuspended 回调），不依赖 sleep
        try await reuserGate.waitForArrival()
        // B 复用不调 measurer：callCount 应仍为 1（若 B 启动新扫描 callCount 会变 2）
        XCTAssertEqual(gate.callCountValue, 1, "B 应复用 A 的 inflight，不启动新扫描")
        service.cancel()  // 失效 generation，inflight=nil
        gate.release()    // A 的 task 完成 .value(100)，但 generation 失效
        let outcomeA = await a
        let outcomeB = await b
        guard case .cancelled = outcomeA else {
            return XCTFail("创建者 A 应收到 .cancelled，实际：\(outcomeA)")
        }
        guard case .cancelled = outcomeB else {
            return XCTFail("复用者 B 应收到 .cancelled，实际：\(outcomeB)")
        }
        service.onReuserSuspended = nil
    }

    // 变体：clear 失效后创建者与复用者都收 .cancelled
    @MainActor
    func testReuserAndCreatorBothReceiveCancelledAfterClear() async throws {
        let gate = LateSuccessMeasurer()
        let measurer: DirectoryMeasurer = { url, cat in await gate.measure(url, cat) }
        let mock = MockImageCacheClearing(clearedBytesReturn: 0)
        let reuserGate = ReuserGate()
        let root = try makeTempDir()
        let paths = makePaths(root: root)
        let storeURL = root.appendingPathComponent("default.store", isDirectory: false)
        let service = makeService(paths: paths, storeURL: storeURL, clearing: mock,
                                  clock: fixedClock(), measureDirectory: measurer)
        service.onReuserSuspended = { await reuserGate.arrived() }
        async let a: ScanOutcome = service.refresh()
        try await waitForCondition { gate.callCountValue >= 1 && gate.isRegistered }
        async let b: ScanOutcome = service.refresh()
        // 确定性门闩：等 B 已进入 await existing.value（onReuserSuspended 回调），不依赖 sleep
        try await reuserGate.waitForArrival()
        // B 复用不调 measurer：callCount 应仍为 1（若 B 启动新扫描 callCount 会变 2）
        XCTAssertEqual(gate.callCountValue, 1, "B 应复用 A 的 inflight，不启动新扫描")
        // clear 失效 generation + 复核（gate call2 .value(0)）→ .cleared
        let result = try await service.clear(category: .imageCache)
        guard case .cleared = result else {
            return XCTFail("期望 .cleared，实际：\(result)")
        }
        gate.release()  // A 的 task 完成 .value(100)，generation 失效
        let outcomeA = await a
        let outcomeB = await b
        guard case .cancelled = outcomeA else {
            return XCTFail("创建者 A 应收到 .cancelled，实际：\(outcomeA)")
        }
        guard case .cancelled = outcomeB else {
            return XCTFail("复用者 B 应收到 .cancelled，实际：\(outcomeB)")
        }
        service.onReuserSuspended = nil
    }

    // 复用者可能先于创建者恢复，返回 success 前必须已提交 current/lastSuccessful 快照。
    @MainActor
    func testReuserReturnsSuccessWithSnapshotVisible() async throws {
        let gate = LateSuccessMeasurer()  // call1 hang→.value(100)，call2+→.value(0)
        let measurer: DirectoryMeasurer = { url, cat in await gate.measure(url, cat) }
        let reuserGate = ReuserGate()
        let root = try makeTempDir()
        let paths = makePaths(root: root)
        let storeURL = root.appendingPathComponent("default.store", isDirectory: false)
        let service = makeService(paths: paths, storeURL: storeURL, clock: fixedClock(),
                                  measureDirectory: measurer)
        service.onReuserSuspended = { await reuserGate.arrived() }
        async let a: ScanOutcome = service.refresh()  // 创建者 A，hang 在 gate call1
        try await waitForCondition { gate.callCountValue >= 1 && gate.isRegistered }
        async let b: ScanOutcome = service.refresh()  // 复用者 B，await existing.value
        try await reuserGate.waitForArrival()  // 确定性等 B 已进入 await
        XCTAssertEqual(gate.callCountValue, 1, "B 应复用 A 的 inflight，不启动新扫描")
        gate.release()  // A scan 完成 .value(100) → outcome .success
        let outcomeB = await b
        guard case .success = outcomeB else {
            return XCTFail("B 应收 .success，实际：\(outcomeB)")
        }
        // B 返回 success 时 current/lastSuccessful 已同步可见（imageCache=100）
        let current = service.currentSnapshot
        let lastSuccess = await service.lastSuccessfulSnapshot
        XCTAssertEqual(current?.measurements[.imageCache], .value(100),
                       "B 返回 success 后 currentSnapshot 应已同步可见")
        XCTAssertEqual(lastSuccess?.measurements[.imageCache], .value(100),
                       "B 返回 success 后 lastSuccessfulSnapshot 应已同步可见")
        service.onReuserSuspended = nil
        _ = await a
    }

    // MARK: - 并发 clear barrier

    // 同类别并发清理须复用同一任务，屏障持续拒绝普通 refresh，所有调用者返回一致结果。
    @MainActor
    func testConcurrentClearsReuseSingleTaskAndBarrierHolds() async throws {
        let hang = HangableImageCacheClearing(clearedBytesReturn: 0)
        let clearGate = ReuserGate()
        let root = try makeTempDir()
        let paths = makePaths(root: root)
        try FileManager.default.createDirectory(at: try XCTUnwrap(paths.imageCache), withIntermediateDirectories: true)
        let storeURL = root.appendingPathComponent("default.store", isDirectory: false)
        let service = makeService(paths: paths, storeURL: storeURL, clearing: hang,
                                  clock: fixedClock())
        service.onClearReuserSuspended = { await clearGate.arrived() }
        async let clear1: ClearResult = try service.clear(category: .imageCache)
        // 等清理进入且 continuation 已登记，避免释放信号早到。
        try await waitForCondition { hang.isClearAllStarted && hang.isContinuationRegistered }
        // barrier 验证：clear1 持有期间，普通 refresh 必须被拒绝（.cancelled）
        let refreshOutcome = await service.refresh()
        guard case .cancelled = refreshOutcome else {
            return XCTFail("clear 期间普通 refresh 应被 barrier 拒绝为 .cancelled，实际：\(refreshOutcome)")
        }
        // 第二个 clear 复用同一清理 Task（不覆盖 token/不新建 owner）
        async let clear2: ClearResult = try service.clear(category: .imageCache)
        // 确定性等待 clear2 已进入复用 await existing.value（onClearReuserSuspended），不依赖时序猜测
        try await clearGate.waitForArrival()
        // 释放 clearAll，两个 clear 都完成（同一结果 .cleared(0)）
        hang.releaseClearAll()
        let r1 = try await clear1
        let r2 = try await clear2
        guard case .cleared = r1 else { return XCTFail("clear1 期望 .cleared，实际：\(r1)") }
        guard case .cleared = r2 else { return XCTFail("clear2 期望 .cleared，实际：\(r2)") }
        // clearAllCoordinated 只被调用一次（两个 clear 复用同一 Task）
        XCTAssertEqual(hang.clearAllCallCountValue, 1, "并发 clear 应复用同一清理 Task，clearAll 只调用 1 次")
        // barrier 结束后 currentSnapshot 一致（imageCache=0）
        let current = service.currentSnapshot
        XCTAssertEqual(current?.measurements[.imageCache], .value(0),
                       "barrier 结束后 currentSnapshot 应一致 imageCache=0")
        service.onClearReuserSuspended = nil
    }

    // 复用清理返回后立即发起新清理，必须产生新任务；迟到旧调用者不能清除新屏障。
    @MainActor
    func testClear3StartsNewOperationAfterBarrierEnds() async throws {
        let hang = HangableImageCacheClearing(clearedBytesReturn: 0)
        let clearGate = ReuserGate()
        let root = try makeTempDir()
        let paths = makePaths(root: root)
        try FileManager.default.createDirectory(at: try XCTUnwrap(paths.imageCache), withIntermediateDirectories: true)
        let storeURL = root.appendingPathComponent("default.store", isDirectory: false)
        let service = makeService(paths: paths, storeURL: storeURL, clearing: hang,
                                  clock: fixedClock())
        service.onClearReuserSuspended = { await clearGate.arrived() }
        // clear1 owner：hang 在 clearAllCoordinated（第一轮）
        async let clear1: ClearResult = try service.clear(category: .imageCache)
        try await waitForCondition { hang.isClearAllStarted && hang.isContinuationRegistered }
        XCTAssertEqual(hang.clearAllCallCountValue, 1, "clear1 启动第一轮 clearAll")
        // clear2 复用同一 Task
        async let clear2: ClearResult = try service.clear(category: .imageCache)
        try await clearGate.waitForArrival()  // clear2 已进入复用 await
        hang.releaseClearAll()
        let r2 = try await clear2
        guard case .cleared = r2 else { return XCTFail("clear2 期望 .cleared，实际：\(r2)") }
        // barrier 已结束（clearTask=nil）：clear3 必须启动新 owner，不复用已完成旧 Task
        async let clear3: ClearResult = try service.clear(category: .imageCache)
        try await waitForCondition { hang.clearAllCallCountValue >= 2 && hang.isContinuationRegistered }
        XCTAssertEqual(hang.clearAllCallCountValue, 2, "clear3 启动第二轮 clearAll（新 owner）")
        hang.releaseClearAll()
        let r3 = try await clear3
        guard case .cleared = r3 else { return XCTFail("clear3 期望 .cleared，实际：\(r3)") }
        let r1 = try await clear1  // 收尾旧 owner（迟到恢复，id 不匹配幂等跳过）
        guard case .cleared = r1 else { return XCTFail("clear1 期望 .cleared，实际：\(r1)") }
        // 最终 clearAll 调用计数为 2（clear1/clear2 复用第一轮，clear3 第二轮）
        XCTAssertEqual(hang.clearAllCallCountValue, 2,
                       "clearAll 总调用 2 次：第一轮复用 + 第二轮 clear3")
        service.onClearReuserSuspended = nil
    }

    // 清理失败后立即 refresh 应返回 success/partial，证明屏障已释放。
    @MainActor
    func testClearFailureThenRefreshStartsNormalScan() async throws {
        let root = try makeTempDir()
        let paths = makePaths(root: root)
        let storeURL = root.appendingPathComponent("default.store", isDirectory: false)
        let mock = MockImageCacheClearing(shouldThrow: true)
        let fixedZero: DirectoryMeasurer = { _, _ in .value(0) }
        let service = makeService(paths: paths, storeURL: storeURL, clearing: mock,
                                  clock: fixedClock(), measureDirectory: fixedZero)
        do {
            _ = try await service.clear(category: .imageCache)
            XCTFail("清理失败应 throw ClearError")
        } catch ClearError.io {
        } catch {
            return XCTFail("应 throw ClearError.io，实际：\(error)")
        }
        // clear 失败后 barrier 已释放，refresh 不应得 .cancelled
        let outcome = await service.refresh()
        guard case .success = outcome else {
            return XCTFail("clear 失败后 refresh 应启动正常扫描（.success），实际：\(outcome)")
        }
    }

    // 清理失败后的再次 clear 必须启动新任务，不能复用旧失败结果。
    @MainActor
    func testClearFailureThenSecondClearStartsNewOperation() async throws {
        let root = try makeTempDir()
        let paths = makePaths(root: root)
        let storeURL = root.appendingPathComponent("default.store", isDirectory: false)
        let mock = MockImageCacheClearing(shouldThrow: true)
        let fixedZero: DirectoryMeasurer = { _, _ in .value(0) }
        let service = makeService(paths: paths, storeURL: storeURL, clearing: mock,
                                  clock: fixedClock(), measureDirectory: fixedZero)
        do {
            _ = try await service.clear(category: .imageCache)
        } catch ClearError.io {
        } catch {
            return XCTFail("首次 clear 应 throw ClearError.io，实际：\(error)")
        }
        let count1 = await mock.clearAllCallCount
        XCTAssertEqual(count1, 1, "首次 clear 调用 clearAll 1 次")
        // 第二次 clear 不复用旧失败 Task，启动新 owner（clearAll 计数 2）
        do {
            _ = try await service.clear(category: .imageCache)
        } catch ClearError.io {
        } catch {
            return XCTFail("第二次 clear 应 throw ClearError.io，实际：\(error)")
        }
        let count2 = await mock.clearAllCallCount
        XCTAssertEqual(count2, 2, "第二次 clear 启动新 clearAll，总调用 2 次")
    }

    // 并发调用者共享清理错误且释放屏障；后续清理切换为成功时应能重新启动。
    @MainActor
    func testConcurrentClearsShareFailureThenClear3Succeeds() async throws {
        let hang = HangableImageCacheClearing(clearedBytesReturn: 0, shouldThrow: true)
        let clearGate = ReuserGate()
        let root = try makeTempDir()
        let paths = makePaths(root: root)
        let storeURL = root.appendingPathComponent("default.store", isDirectory: false)
        let fixedZero: DirectoryMeasurer = { _, _ in .value(0) }
        let service = makeService(paths: paths, storeURL: storeURL, clearing: hang,
                                  clock: fixedClock(), measureDirectory: fixedZero)
        service.onClearReuserSuspended = { await clearGate.arrived() }
        // clear1 owner：hang 在 clearAllCoordinated（第一轮，将拋错）
        async let clear1: ClearResult = try service.clear(category: .imageCache)
        try await waitForCondition { hang.isClearAllStarted && hang.isContinuationRegistered }
        XCTAssertEqual(hang.clearAllCallCountValue, 1)
        // clear2 复用同一失败 Task
        async let clear2: ClearResult = try service.clear(category: .imageCache)
        try await clearGate.waitForArrival()
        // 释放第一轮 → clearAllCoordinated 拋 ClearError.io
        hang.releaseClearAll()
        // 两者都收到同一错误
        var err1: ClearError?
        do { _ = try await clear1 } catch let e as ClearError { err1 = e }
        var err2: ClearError?
        do { _ = try await clear2 } catch let e as ClearError { err2 = e }
        guard case .io = err1 else { return XCTFail("clear1 应 throw ClearError.io，实际：\(String(describing: err1))") }
        guard case .io = err2 else { return XCTFail("clear2 应 throw ClearError.io，实际：\(String(describing: err2))") }
        // barrier 已清理：切换 mock 为不拋，clear3 新启成功
        hang.setShouldThrow(false)
        async let clear3: ClearResult = try service.clear(category: .imageCache)
        try await waitForCondition { hang.clearAllCallCountValue >= 2 && hang.isContinuationRegistered }
        XCTAssertEqual(hang.clearAllCallCountValue, 2, "clear3 启动第二轮 clearAll（新 owner）")
        hang.releaseClearAll()  // 第二轮成功
        let r3 = try await clear3
        guard case .cleared = r3 else { return XCTFail("clear3 期望 .cleared，实际：\(r3)") }
        service.onClearReuserSuspended = nil
    }

    // 清理复用者返回前必须释放屏障，使紧随其后的 refresh 能正常扫描。
    @MainActor
    func testClearReuserThenRefreshStartsNormalScan() async throws {
        let hang = HangableImageCacheClearing(clearedBytesReturn: 0)
        let clearGate = ReuserGate()
        let root = try makeTempDir()
        let paths = makePaths(root: root)
        try FileManager.default.createDirectory(at: try XCTUnwrap(paths.imageCache), withIntermediateDirectories: true)
        let storeURL = root.appendingPathComponent("default.store", isDirectory: false)
        let service = makeService(paths: paths, storeURL: storeURL, clearing: hang,
                                  clock: fixedClock())
        service.onClearReuserSuspended = { await clearGate.arrived() }
        async let clear1: ClearResult = try service.clear(category: .imageCache)
        try await waitForCondition { hang.isClearAllStarted && hang.isContinuationRegistered }
        async let clear2: ClearResult = try service.clear(category: .imageCache)
        try await clearGate.waitForArrival()  // clear2 已进入复用 await existing.value
        hang.releaseClearAll()
        let r2 = try await clear2  // 复用者返回 .cleared
        guard case .cleared = r2 else {
            return XCTFail("clear2 期望 .cleared，实际：\(r2)")
        }
        // 复用者返回后立即 refresh，barrier 已收口 → 正常扫描 .success
        let outcome = await service.refresh()
        guard case .success = outcome else {
            return XCTFail("clear 复用者返回后 refresh 应启动正常扫描（.success），实际：\(outcome)")
        }
        _ = try await clear1
        service.onClearReuserSuspended = nil
    }

    // MARK: - currentSnapshot

    // partial 更新 currentSnapshot 但不更新 lastSuccessfulSnapshot
    @MainActor
    func testCurrentSnapshotUpdatedOnPartialNotLastSuccessful() async throws {
        let failingDir: DirectoryMeasurer = { _, cat in
            cat == .imageCache ? .failed("注入失败") : .value(0)
        }
        let root = try makeTempDir()
        let paths = makePaths(root: root)
        let storeURL = root.appendingPathComponent("default.store", isDirectory: false)
        let service = makeService(paths: paths, storeURL: storeURL, clock: fixedClock(),
                                  measureDirectory: failingDir)
        let outcome = await service.refresh()
        guard case .partial = outcome else {
            return XCTFail("期望 .partial，实际：\(outcome)")
        }
        let current = service.currentSnapshot
        XCTAssertNotNil(current, "partial 应更新 currentSnapshot")
        let lastSuccess = await service.lastSuccessfulSnapshot
        XCTAssertNil(lastSuccess, "partial 不应更新 lastSuccessfulSnapshot")
    }

    // clear 成功但复核 .partial 时 currentSnapshot 应可见 imageCache=0
    @MainActor
    func testClearSuccessPartialUpdatesCurrentSnapshotImageCacheZero() async throws {
        // imageCache 返回 .value(0)；其他类别 .failed → 复核 .partial 但 imageCache=0
        let measurer: DirectoryMeasurer = { _, cat in
            cat == .imageCache ? .value(0) : .failed("其他类别失败")
        }
        let mock = MockImageCacheClearing(clearedBytesReturn: 0)
        let root = try makeTempDir()
        let paths = makePaths(root: root)
        let storeURL = root.appendingPathComponent("default.store", isDirectory: false)
        let service = makeService(paths: paths, storeURL: storeURL, clearing: mock,
                                  clock: fixedClock(), measureDirectory: measurer)
        let result = try await service.clear(category: .imageCache)
        guard case .cleared = result else {
            return XCTFail("imageCache=0 应 .cleared，实际：\(result)")
        }
        let current = service.currentSnapshot
        XCTAssertEqual(current?.measurements[.imageCache], .value(0),
                       "currentSnapshot 应可见 imageCache=0（即使整体 partial）")
        // lastSuccessfulSnapshot 保持 nil（partial 不更新，保持先显语义）
        let lastSuccess = await service.lastSuccessfulSnapshot
        XCTAssertNil(lastSuccess, "partial 不应更新 lastSuccessfulSnapshot")
    }

    // MARK: - clear 复核不受外部 cancel 影响

    // clear 的 forcedRescan 用 clearOperationToken，外部 cancel 不使复核失效。
    @MainActor
    func testClearForcedRescanUnaffectedByExternalCancel() async throws {
        let hang = HangOnCallMeasurer(hangCall: 1)  // forcedRescan 首次 measurer 调用挂起
        let measurer: DirectoryMeasurer = { url, cat in await hang.measure(url, cat) }
        let mock = MockImageCacheClearing(clearedBytesReturn: 0)
        let root = try makeTempDir()
        let paths = makePaths(root: root)
        let storeURL = root.appendingPathComponent("default.store", isDirectory: false)
        let service = makeService(paths: paths, storeURL: storeURL, clearing: mock,
                                  clock: fixedClock(), measureDirectory: measurer)
        async let clearResult: ClearResult = try service.clear(category: .imageCache)
        // clear: invalidate（无 inflight）、isClearing=true、clearAll（mock 快）、forcedRescan hang 在 call1
        try await waitForCondition { hang.callCountValue >= 1 && hang.isRegistered }
        // 外部 cancel：递增 scanGeneration，但不影响 clearOperationTokens / forcedRescan task
        service.cancel()
        // forcedRescan 仍挂起；release 让其完成 .value(0) → .success → .cleared
        hang.release()
        let result = try await clearResult
        guard case .cleared = result else {
            return XCTFail("外部 cancel 不应使 clear 失败，期望 .cleared，实际：\(result)")
        }
        let current = service.currentSnapshot
        XCTAssertEqual(current?.measurements[.imageCache], .value(0),
                       "forcedRescan 不受 cancel 影响，应更新 currentSnapshot 为 imageCache=0")
    }

    // MARK: - 大目录取消 / CancellationError 传递

    // measurer throw CancellationError → scan 返回 .cancelled（不映射 .failed）
    @MainActor
    func testScanReturnsCancelledWhenMeasurerThrowsCancellation() async throws {
        let throwingMeasurer: DirectoryMeasurer = { _, _ in throw CancellationError() }
        let root = try makeTempDir()
        let paths = makePaths(root: root)
        let storeURL = root.appendingPathComponent("default.store", isDirectory: false)
        let service = makeService(paths: paths, storeURL: storeURL, clock: fixedClock(),
                                  measureDirectory: throwingMeasurer)
        let outcome = await service.refresh()
        guard case .cancelled = outcome else {
            return XCTFail("measurer throw CancellationError → scan 应 .cancelled，实际：\(outcome)")
        }
        let current = service.currentSnapshot
        XCTAssertNil(current, "cancelled 不应更新 currentSnapshot")
    }

    // 当前测试覆盖测量器取消向上传播；递归大目录扫描的实际取消响应仍需运行时验证。

    // MARK: - 清理许可与结果

    @MainActor
    func testClearabilityMapping() {
        let root = try? makeTempDir()
        guard let r = root else { return XCTFail("临时目录创建失败") }
        let paths = makePaths(root: r)
        let storeURL = r.appendingPathComponent("default.store", isDirectory: false)
        let service = makeService(paths: paths, storeURL: storeURL, clock: fixedClock())
        XCTAssertEqual(service.clearability(of: .imageCache), .clearable)
        XCTAssertEqual(service.clearability(of: .temporaryFiles), .readOnly)
        XCTAssertEqual(service.clearability(of: .avatarUserData), .readOnly)
        XCTAssertEqual(service.clearability(of: .swiftDataHistory), .readOnly)
        XCTAssertEqual(service.clearability(of: .subtitleUserData), .readOnly)
    }

    @MainActor
    func testClearImageCacheReturnsClearedAndRescansValueZero() async throws {
        #if DEBUG
        let root = try makeTempDir(prefix: "clear")
        let images = root.appendingPathComponent("images", isDirectory: true)
        let cache = ImageDiskCache(directory: images)
        let storeURL = root.appendingPathComponent("default.store", isDirectory: false)
        let paths = StoragePaths(
            imageCache: images,
            audioCache: root.appendingPathComponent("audio", isDirectory: true),
            temporaryFiles: root.appendingPathComponent("tmp", isDirectory: true),
            avatarUserData: root.appendingPathComponent("avatars", isDirectory: true),
            subtitleUserData: SubtitleLibraryPaths.directory(in: root))
        let subtitleDirectory = try XCTUnwrap(paths.subtitleUserData)
        let protectedFiles: [(URL, Int)] = [
            (subtitleDirectory.appendingPathComponent("Assets/saved.lrc"), 96),
            (subtitleDirectory.appendingPathComponent("Index/library.json"), 32)
        ]
        for (file, size) in protectedFiles { try writeFile(at: file, size: size) }
        guard let url = URL(string: "https://example.com/clear.png") else {
            return XCTFail("URL 构造失败")
        }
        let epoch = await cache.currentWriteEpoch()
        await cache.write(url, data: Data(repeating: 0x01, count: 1024), expectedEpoch: epoch)
        let service = makeService(paths: paths, storeURL: storeURL, clearing: cache,
                                  clock: fixedClock())
        let before = await service.refresh()
        guard case .success(let beforeSnap) = before else {
            return XCTFail("清理前应 .success，实际：\(before)")
        }
        guard case .value(let beforeBytes) = beforeSnap.measurements[.imageCache] ?? .missing else {
            return XCTFail("清理前 imageCache 应为 .value")
        }
        XCTAssertTrue(beforeBytes > 0)
        let result = try await service.clear(category: .imageCache)
        guard case .cleared(let cleared) = result else {
            return XCTFail("期望 .cleared，实际：\(result)")
        }
        XCTAssertEqual(cleared, beforeBytes)
        let stored = await service.lastSuccessfulSnapshot
        XCTAssertEqual(stored?.measurements[.imageCache], .value(0))
        XCTAssertEqual(stored?.measurements[.subtitleUserData], .value(128))
        for (file, size) in protectedFiles {
            XCTAssertEqual(try Data(contentsOf: file), Data(repeating: 0xAA, count: size),
                           "清图片缓存不能改变本地字幕资产和索引")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: images.path))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: images.appendingPathComponent(".cache_version").path))
        #else
        throw XCTSkip("clear 端到端测试需 DEBUG 可注入目录 init")
        #endif
    }

    @MainActor
    func testClearReadOnlyReturnsRejectedWithoutDelegating() async throws {
        let root = try makeTempDir()
        let paths = makePaths(root: root)
        let subtitleDirectory = try XCTUnwrap(paths.subtitleUserData)
        let asset = subtitleDirectory.appendingPathComponent("Assets/saved.lrc")
        let index = subtitleDirectory.appendingPathComponent("Index/library.json")
        try writeFile(at: asset, size: 64)
        try writeFile(at: index, size: 32)
        let storeURL = root.appendingPathComponent("default.store", isDirectory: false)
        let mock = MockImageCacheClearing()
        let service = makeService(paths: paths, storeURL: storeURL, clearing: mock,
                                  clock: fixedClock())
        let tmpResult = try await service.clear(category: .temporaryFiles)
        XCTAssertEqual(tmpResult, .rejectedReadOnly)
        let avatarResult = try await service.clear(category: .avatarUserData)
        XCTAssertEqual(avatarResult, .rejectedReadOnly)
        let sdResult = try await service.clear(category: .swiftDataHistory)
        XCTAssertEqual(sdResult, .rejectedReadOnly)
        let subtitleResult = try await service.clear(category: .subtitleUserData)
        XCTAssertEqual(subtitleResult, .rejectedReadOnly)
        XCTAssertEqual(try Data(contentsOf: asset), Data(repeating: 0xAA, count: 64))
        XCTAssertEqual(try Data(contentsOf: index), Data(repeating: 0xAA, count: 32))
        let clearCount = await mock.clearAllCallCount
        XCTAssertEqual(clearCount, 0)
    }

    // MARK: - 路径互斥

    @MainActor
    func testPathMutualExclusionUserDataAndSwiftDataSeparate() async throws {
        let root = try makeTempDir()
        let paths = makePaths(root: root)
        guard let avatarDir = paths.avatarUserData else {
            return XCTFail("avatarUserData 路径不应为 nil")
        }
        try writeFile(at: avatarDir.appendingPathComponent("hash1"), size: 256)
        let subtitles = try XCTUnwrap(paths.subtitleUserData)
        try writeFile(at: subtitles.appendingPathComponent("Assets/content.lrc"), size: 1024)
        try writeFile(at: subtitles.appendingPathComponent("Index/library.json"), size: 128)
        try writeFile(at: subtitles.appendingPathComponent("Imports/pending/package.zip"), size: 256)
        try writeFile(at: subtitles.appendingPathComponent("Index/.recovery"), size: 16)
        let storeURL = root.appendingPathComponent("default.store", isDirectory: false)
        try writeFile(at: storeURL, size: 512)
        let service = makeService(paths: paths, storeURL: storeURL, clock: fixedClock())
        let outcome = await service.refresh()
        guard case .success(let snap) = outcome else {
            return XCTFail("期望 .success，实际：\(outcome)")
        }
        XCTAssertEqual(snap.measurements[.avatarUserData], .value(256))
        XCTAssertEqual(snap.measurements[.swiftDataHistory], .value(512))
        XCTAssertEqual(snap.measurements[.subtitleUserData], .value(1024 + 128 + 256 + 16))
        XCTAssertEqual(snap.aggregate().knownBytes, 256 + 512 + 1024 + 128 + 256 + 16)
        XCTAssertEqual(Set(snap.measurements.keys), Set(StorageCategory.allCases))
    }

    @MainActor
    func testProductionSubtitlePathUsesSharedLibraryLocationWithoutCreatingIt() throws {
        let root = try makeTempDir()
        let appSupport = root.appendingPathComponent("Application Support", isDirectory: true)
        let paths = StorageAccountingService.resolveProductionPaths(
            cachesURL: root.appendingPathComponent("Caches"), appSupportURL: appSupport)
        XCTAssertEqual(paths.subtitleUserData, SubtitleLibraryPaths.directory(in: appSupport))
        XCTAssertEqual(paths.subtitleUserData?.path,
                       appSupport.appendingPathComponent("SubtitleLibrary", isDirectory: true).path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: appSupport.path))
    }

    // 标准目录解析失败应保留 nil；临时文件类别仍绑定完整 NSTemporaryDirectory。
    @MainActor
    func testProductionPathsNilCachesAppSupportTmpIsFullTemporary() {
        let paths = StorageAccountingService.resolveProductionPaths(
            cachesURL: nil, appSupportURL: nil)
        XCTAssertNil(paths.imageCache, "caches 解析失败 → imageCache 路径为 nil")
        XCTAssertNil(paths.avatarUserData, "appSupport 解析失败 → avatarUserData 路径为 nil")
        XCTAssertNil(paths.subtitleUserData, "appSupport 解析失败 → 字幕路径为 nil")
        // 临时文件类别覆盖完整临时目录。
        XCTAssertEqual(paths.temporaryFiles?.standardizedFileURL.path,
                       URL(fileURLWithPath: NSTemporaryDirectory()).standardizedFileURL.path,
                       "temporaryFiles 应为整个 NSTemporaryDirectory()")
    }

    // 解析失败时路径为 nil → 扫描返回 .failed（不创建 fallback，不显示 missing/0）
    @MainActor
    func testScanNilPathProducesFailedNotMissing() async throws {
        let paths = StorageAccountingService.resolveProductionPaths(
            cachesURL: nil, appSupportURL: nil)
        // 注入固定 .value(0) measurer（不扫真实 tmp），但路径 nil 的类别不调 measurer 直接 .failed
        let fixedZero: DirectoryMeasurer = { _, _ in .value(0) }
        let storeURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("p7-nil-store-\(UUID().uuidString).store", isDirectory: false)
        let service = makeService(paths: paths, storeURL: storeURL, clock: fixedClock(),
                                  measureDirectory: fixedZero)
        let outcome = await service.refresh()
        guard case .partial(let snap) = outcome else {
            return XCTFail("路径 nil 的类别 .failed → 应 .partial，实际：\(outcome)")
        }
        // imageCache/avatarUserData 路径 nil → .failed（不是 .missing、不是 .value(0)）
        if case .failed = snap.measurements[.imageCache] ?? .missing {
        } else {
            XCTFail("imageCache 路径 nil 应 .failed，实际：\(snap.measurements[.imageCache] ?? .missing)")
        }
        if case .failed = snap.measurements[.avatarUserData] ?? .missing {
        } else {
            XCTFail("avatarUserData 路径 nil 应 .failed，实际：\(snap.measurements[.avatarUserData] ?? .missing)")
        }
        guard case .failed = snap.measurements[.subtitleUserData] else {
            return XCTFail("字幕路径不可解析必须显示计量失败")
        }
        // temporaryFiles 非 nil（NSTemporaryDirectory）→ measurer 返回 .value(0)
        XCTAssertEqual(snap.measurements[.temporaryFiles], .value(0))
    }

    // MARK: - measuredAt 完成时刻

    @MainActor
    func testMeasuredAtIsCompletionTimeNotStartTime() async throws {
        // 用推进时钟：measurer 每次调用推进时钟 +1。
        // 若 measuredAt 是开始时刻 → Date(1)；若是完成时刻 → measurer 推进后的值。
        let clock = AdvancingClock()
        let measurer: DirectoryMeasurer = { _, _ in
            clock.advance()
            return .value(0)
        }
        let root = try makeTempDir()
        let paths = makePaths(root: root)
        let storeURL = root.appendingPathComponent("default.store", isDirectory: false)
        let service = makeService(paths: paths, storeURL: storeURL, clock: clock.now,
                                  measureDirectory: measurer)
        let outcome = await service.refresh()
        guard case .success(let snap) = outcome else {
            return XCTFail("期望 .success，实际：\(outcome)")
        }
        // image/tmp/avatar/subtitle 4 次 measurer 各推进 1 → 时钟 Date(5)；
        // scan 完成调 now() → Date(5)（完成时刻），非开始 Date(1)
        XCTAssertEqual(snap.measuredAt, Date(timeIntervalSince1970: 5),
                       "measuredAt 应为扫描完成时刻（measurer 推进后），非开始时刻")
    }

    // MARK: - 迟到写 barrier：真实 ImageDiskCache + 临时目录

    func testLateWriteWithStaleEpochDiscardedNoRevival() async throws {
        #if DEBUG
        let root = try makeTempDir(prefix: "barrier")
        let images = root.appendingPathComponent("images", isDirectory: true)
        let cache = ImageDiskCache(directory: images)
        guard let url = URL(string: "https://example.com/img.png") else {
            return XCTFail("URL 构造失败")
        }
        let epoch0 = await cache.currentWriteEpoch()
        await cache.write(url, data: Data(repeating: 0x01, count: 64), expectedEpoch: epoch0)
        let before = try await StorageAccountingService.defaultMeasureDirectory(at: images, category: .imageCache)
        XCTAssertEqual(before, .value(64))
        let epochBefore = await cache.currentWriteEpoch()
        let cleared = try await cache.clearAllCoordinated()
        XCTAssertTrue(cleared > 0)
        let epochAfter = await cache.currentWriteEpoch()
        XCTAssertTrue(epochAfter > epochBefore)
        await cache.write(url, data: Data(repeating: 0x02, count: 128), expectedEpoch: epochBefore)
        let after = try await StorageAccountingService.defaultMeasureDirectory(at: images, category: .imageCache)
        XCTAssertEqual(after, .value(0), "旧 epoch 迟到写应被丢弃，缓存不复活")
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: images.appendingPathComponent(".cache_version").path))
        #else
        throw XCTSkip("迟到写 barrier 测试需 DEBUG 可注入目录 init")
        #endif
    }

    func testWriteWithCurrentEpochSucceeds() async throws {
        #if DEBUG
        let root = try makeTempDir(prefix: "barrier-ok")
        let images = root.appendingPathComponent("images", isDirectory: true)
        let cache = ImageDiskCache(directory: images)
        guard let url = URL(string: "https://example.com/ok.png") else {
            return XCTFail("URL 构造失败")
        }
        let epoch = await cache.currentWriteEpoch()
        await cache.write(url, data: Data(repeating: 0x01, count: 32), expectedEpoch: epoch)
        let bytes = try await StorageAccountingService.defaultMeasureDirectory(at: images, category: .imageCache)
        XCTAssertEqual(bytes, .value(32))
        #else
        throw XCTSkip("需 DEBUG 可注入目录 init")
        #endif
    }

    func testCurrentBytesRecursiveExcludesCacheVersion() async throws {
        #if DEBUG
        let root = try makeTempDir(prefix: "curbytes")
        let images = root.appendingPathComponent("images", isDirectory: true)
        let cache = ImageDiskCache(directory: images)
        guard let url1 = URL(string: "https://example.com/a.png"),
              let url2 = URL(string: "https://example.com/b.png") else {
            return XCTFail("URL 构造失败")
        }
        let epoch = await cache.currentWriteEpoch()
        await cache.write(url1, data: Data(repeating: 0x01, count: 1024), expectedEpoch: epoch)
        await cache.write(url2, data: Data(repeating: 0x02, count: 2048), expectedEpoch: epoch)
        let bytes = await cache.currentBytes()
        XCTAssertEqual(bytes, 1024 + 2048)
        #else
        throw XCTSkip("currentBytes 递归测试需 DEBUG 可注入目录 init")
        #endif
    }

    func testClearAllCoordinatedPreservesDirectoryAndCacheVersion() async throws {
        #if DEBUG
        let root = try makeTempDir(prefix: "clearco")
        let images = root.appendingPathComponent("images", isDirectory: true)
        let cache = ImageDiskCache(directory: images)
        guard let url = URL(string: "https://example.com/co.png") else {
            return XCTFail("URL 构造失败")
        }
        let epoch = await cache.currentWriteEpoch()
        await cache.write(url, data: Data(repeating: 0x01, count: 500), expectedEpoch: epoch)
        let cleared = try await cache.clearAllCoordinated()
        XCTAssertEqual(cleared, 500)
        XCTAssertTrue(FileManager.default.fileExists(atPath: images.path))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: images.appendingPathComponent(".cache_version").path))
        let after = await cache.currentWriteEpoch()
        XCTAssertTrue(after > epoch)
        #else
        throw XCTSkip("clearAllCoordinated 测试需 DEBUG 可注入目录 init")
        #endif
    }

    // 文件属性读取及目录枚举失败的实际传播仍需运行时验证；此处没有可靠的故障注入。
}

// MARK: - Mock / 辅助类型

/// 图片缓存清理 mock：记录 clearAll 调用次数，可配置返回字节/是否抛错。
actor MockImageCacheClearing: ImageCacheClearing {
    private(set) var clearAllCallCount: Int = 0
    private(set) var epoch: UInt64 = 0
    private let clearedBytesReturn: Int64
    private let shouldThrow: Bool

    init(clearedBytesReturn: Int64 = 0, shouldThrow: Bool = false) {
        self.clearedBytesReturn = clearedBytesReturn
        self.shouldThrow = shouldThrow
    }

    func currentWriteEpoch() async -> UInt64 { epoch }

    func clearAllCoordinated() async throws -> Int64 {
        clearAllCallCount += 1
        epoch &+= 1
        if shouldThrow { throw ClearError.io }
        return clearedBytesReturn
    }
}

/// 音频清理接口桩，可控制字节数、抛错和实际删除；默认删除文件以供复核。
actor MockAudioCacheClearer: AudioCacheClearing {
    private(set) var clearAllCallCount: Int = 0
    private(set) var currentCachedBytesCallCount: Int = 0
    let rootURL: URL
    private let clearedBytesReturn: Int64
    private let cachedBytesReturn: Int64
    private let shouldThrow: Bool
    private let cachedBytesShouldThrow: Bool
    private let actuallyDelete: Bool

    init(clearedBytesReturn: Int64 = 0,
         cachedBytesReturn: Int64 = 0,
         shouldThrow: Bool = false,
         cachedBytesShouldThrow: Bool = false,
         rootURL: URL,
         actuallyDelete: Bool = true) {
        self.clearedBytesReturn = clearedBytesReturn
        self.cachedBytesReturn = cachedBytesReturn
        self.shouldThrow = shouldThrow
        self.cachedBytesShouldThrow = cachedBytesShouldThrow
        self.rootURL = rootURL
        self.actuallyDelete = actuallyDelete
    }

    func clearAllCoordinated() async throws -> Int64 {
        clearAllCallCount += 1
        if shouldThrow { throw ClearError.io }
        if actuallyDelete {
            let shards = rootURL.appendingPathComponent("shards")
            try? FileManager.default.removeItem(at: shards)
            try? FileManager.default.createDirectory(at: shards, withIntermediateDirectories: true)
        }
        return clearedBytesReturn
    }

    func currentCachedBytes() async throws -> Int64 {
        currentCachedBytesCallCount += 1
        if cachedBytesShouldThrow { throw ClearError.io }
        return cachedBytesReturn
    }
}

/// 递增时钟（线程安全），用于 single-flight / 新任务判定。
final class CounterClock: @unchecked Sendable {
    private let lock = NSLock()
    private var counter: Int64 = 0
    func next() -> Date {
        lock.lock(); defer { lock.unlock() }
        counter += 1
        return Date(timeIntervalSince1970: TimeInterval(counter))
    }
}

/// 推进时钟（线程安全）：advance() 推进 +1，now() 返回当前值。
/// 用于 measuredAt 完成时刻验证。
final class AdvancingClock: @unchecked Sendable {
    private let lock = NSLock()
    private var counter: Int64 = 1
    func advance() { lock.lock(); counter += 1; lock.unlock() }
    func now() -> Date { lock.lock(); defer { lock.unlock() }; return Date(timeIntervalSince1970: TimeInterval(counter)) }
}

/// 首次测量挂起，取消或释放后返回零；用于验证扫描仍须将任务取消传播给调用方。
final class CooperativeHangMeasurer: @unchecked Sendable {
    private let lock = NSLock()
    private var callCount = 0
    private var continuation: CheckedContinuation<Void, Never>?
    private var cancelled = false

    func measure(_ url: URL, _ category: StorageCategory) async -> CategoryMeasurement {
        lock.lock(); callCount += 1; lock.unlock()
        return await withTaskCancellationHandler(operation: {
            await withCheckedContinuation { c in
                self.lock.lock()
                if self.cancelled {
                    self.lock.unlock()
                    c.resume()
                    return
                }
                self.continuation = c
                self.lock.unlock()
            }
            return .value(0)
        }, onCancel: {
            self.lock.lock()
            self.cancelled = true
            let c = self.continuation
            self.continuation = nil
            self.lock.unlock()
            c?.resume()
        })
    }

    var callCountValue: Int { lock.lock(); defer { lock.unlock() }; return callCount }
}

/// 首次测量忽略取消，释放后返回旧值 100；后续返回零，以验证迟到结果隔离。
/// 须先等待 continuation 登记再释放，避免丢信号。
final class LateSuccessMeasurer: @unchecked Sendable {
    private let lock = NSLock()
    private var callCount = 0
    private var gate: CheckedContinuation<Void, Never>?
    private var registered = false

    func measure(_ url: URL, _ category: StorageCategory) async -> CategoryMeasurement {
        lock.lock(); callCount += 1; let n = callCount; lock.unlock()
        if n == 1 {
            await withCheckedContinuation { c in
                self.lock.lock(); self.gate = c; self.registered = true; self.lock.unlock()
            }
            return .value(100)
        }
        return .value(0)
    }

    func release() {
        lock.lock(); let c = gate; gate = nil; lock.unlock()
        c?.resume()
    }

    var callCountValue: Int { lock.lock(); defer { lock.unlock() }; return callCount }
    var isRegistered: Bool { lock.lock(); defer { lock.unlock() }; return registered }
}

/// 顺序 measurer：前 successThreshold 次返回 .value(100)，之后返回 .failed。
final class SequencedMeasurer: @unchecked Sendable {
    private let lock = NSLock()
    private var callCount = 0
    private let successThreshold: Int

    init(successThreshold: Int) { self.successThreshold = successThreshold }

    func measure(_ url: URL, _ category: StorageCategory) async -> CategoryMeasurement {
        lock.lock(); callCount += 1; let n = callCount; lock.unlock()
        return n <= successThreshold ? .value(100) : .failed("B 轮失败")
    }
}

/// 测试超时错误（waitForCondition 超时时 throw 中止调用路径）。
struct TestTimeoutError: Error { let message: String; init(_ m: String) { message = m } }

/// NSLock 保护可重复挂起的清理桩；门闩确认 continuation 登记，提前释放则缓存 pendingRelease。
/// 每次清理重新登记，支持验证复用结束后能开始下一次清理。
final class HangableImageCacheClearing: ImageCacheClearing, @unchecked Sendable {
    private let lock = NSLock()
    private var epoch: UInt64 = 0
    private var clearAllStarted = false
    private var clearAllCallCount = 0
    private var continuation: CheckedContinuation<Int64, Error>?
    private var pendingRelease = false
    private var registered = false
    private let clearedBytesReturn: Int64
    private var shouldThrow: Bool

    init(clearedBytesReturn: Int64, shouldThrow: Bool = false) {
        self.clearedBytesReturn = clearedBytesReturn
        self.shouldThrow = shouldThrow
    }

    /// 切换后续清理的错误结果，覆盖失败后重试。
    func setShouldThrow(_ value: Bool) {
        lock.lock(); shouldThrow = value; lock.unlock()
    }

    func currentWriteEpoch() async -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        return epoch
    }

    func clearAllCoordinated() async throws -> Int64 {
        lock.lock()
        // 每次调用重置门闩，避免上次释放状态污染下一次清理。
        clearAllStarted = true
        clearAllCallCount += 1
        epoch &+= 1
        registered = false
        let hasPending = pendingRelease
        pendingRelease = false
        lock.unlock()
        if hasPending {
            // pendingRelease 早到：若 shouldThrow 则拋，否则返回
            if shouldThrow { throw ClearError.io }
            return clearedBytesReturn
        }
        try await withCheckedThrowingContinuation { c in
            self.lock.lock()
            self.continuation = c
            self.registered = true
            self.lock.unlock()
        }
        return clearedBytesReturn
    }

    func releaseClearAll() {
        lock.lock()
        if let c = continuation {
            continuation = nil
            let willThrow = shouldThrow
            lock.unlock()
            if willThrow {
                // 通过清理错误验证失败路径也释放屏障。
                c.resume(throwing: ClearError.io)
            } else {
                c.resume(returning: clearedBytesReturn)
            }
        } else {
            // release 早于 continuation 登记：缓存 pending，clearAll 时直接返回
            // （shouldThrow 场景下 pending 也按抛错处理）
            if shouldThrow {
                pendingRelease = true
            } else {
                pendingRelease = true
            }
            lock.unlock()
        }
    }

    var isClearAllStarted: Bool { lock.lock(); defer { lock.unlock() }; return clearAllStarted }
    var isContinuationRegistered: Bool { lock.lock(); defer { lock.unlock() }; return registered }
    var clearAllCallCountValue: Int { lock.lock(); defer { lock.unlock() }; return clearAllCallCount }
}

/// 在指定调用挂起且忽略取消，其他调用返回零，用于验证清理复核不受外部取消影响。
/// 须等待 isRegistered 再释放。
final class HangOnCallMeasurer: @unchecked Sendable {
    private let lock = NSLock()
    private let hangCall: Int
    private var callCount = 0
    private var continuation: CheckedContinuation<Void, Never>?
    private var registered = false

    init(hangCall: Int) { self.hangCall = hangCall }

    func measure(_ url: URL, _ category: StorageCategory) async -> CategoryMeasurement {
        lock.lock(); callCount += 1; let n = callCount; lock.unlock()
        if n == hangCall {
            await withCheckedContinuation { c in
                lock.lock(); continuation = c; registered = true; lock.unlock()
            }
        }
        return .value(0)
    }

    func release() {
        lock.lock(); let c = continuation; continuation = nil; lock.unlock()
        c?.resume()
    }

    var callCountValue: Int { lock.lock(); defer { lock.unlock() }; return callCount }
    var isRegistered: Bool { lock.lock(); defer { lock.unlock() }; return registered }
}

/// 记录测量调用并返回零，用于验证失败后的复核确实执行。
final class CountingMeasurer: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func measure(_ url: URL, _ category: StorageCategory) async -> CategoryMeasurement {
        lock.lock(); count += 1; lock.unlock()
        return .value(0)
    }

    var callCountValue: Int { lock.lock(); defer { lock.unlock() }; return count }
}

/// 记录复用者已进入等待，使测试按条件推进而不猜测调度时序。
actor ReuserGate {
    private var hasArrived = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func arrived() {
        hasArrived = true
        let ws = waiters; waiters = []
        for w in ws { w.resume() }
    }

    func waitForArrival() async {
        if hasArrived { return }
        await withCheckedContinuation { c in waiters.append(c) }
    }
}
