import Foundation
#if canImport(SQLite3)
import SQLite3
#endif

// MARK: - 存储扫描与清理

/// 存储计量覆盖的沙盒类别。
/// 图片、音频及可安全回收的网络与临时缓存可清理；账户头像、历史和本地字幕仅统计。
enum StorageCategory: String, CaseIterable, Hashable, Sendable {
    case imageCache
    case audioCache
    case temporaryFiles
    case avatarUserData
    case swiftDataHistory
    case subtitleUserData
}

/// 分类测量状态：用状态枚举区分 value/missing/failed，不用 Int64 表达 unknown。
enum CategoryMeasurement: Equatable, Sendable {
    case value(Int64)        // 成功扫描，字节数
    case missing             // 目录不存在 → 真实 0，不创建目录
    case failed(String)      // 扫描失败，受控错误摘要；保留旧快照，UI 显示「用量未知」
}

/// 存储快照：包含各类别的原始测量数据，供聚合分析使用。
struct StorageSnapshot: Equatable, Sendable {
    let measuredAt: Date
    let measurements: [StorageCategory: CategoryMeasurement]
}

/// 已纳管总量聚合结果（仅聚合已知字节数）。
struct ManagedTotal: Equatable, Sendable {
    let knownBytes: Int64
    let completeness: Completeness
    enum Completeness: Equatable, Sendable { case complete, partial }
}

extension StorageSnapshot {
    /// 聚合已纳管总量；partial 仍返回 knownBytes（部分和）但 completeness=.partial。
    /// complete 须所有类别齐全且无 .failed；缺 key 视该类 failed，不静默漏计。
    /// Int64 累加用 `addingReportingOverflow`：溢出不回绕，钳为 `Int64.max` 并标记 partial（数据不可靠）。
    func aggregate() -> ManagedTotal {
        var knownBytes: Int64 = 0
        var isComplete = true
        var overflowed = false
        for category in StorageCategory.allCases {
            switch measurements[category] {
            case .value(let bytes):
                let (sum, overflow) = knownBytes.addingReportingOverflow(bytes)
                if overflow { overflowed = true }
                knownBytes = sum
            case .missing:
                break  // 真实 0，不计入也不破坏完整性
            case .failed:
                isComplete = false
            case .none:
                isComplete = false
            }
        }
        if overflowed {
            return ManagedTotal(knownBytes: Int64.max, completeness: .partial)
        }
        return ManagedTotal(knownBytes: knownBytes,
                            completeness: isComplete ? .complete : .partial)
    }

    /// 仅在 completeness==.complete 且 knownBytes>0 时返回 Double；否则 nil（UI 不画误导比例）。
    func categoryRatio(_ category: StorageCategory) -> Double? {
        let total = aggregate()
        guard total.completeness == .complete, total.knownBytes > 0 else { return nil }
        guard case .value(let bytes) = measurements[category] else { return nil }
        return Double(bytes) / Double(total.knownBytes)
    }
}

/// 可清/只读标识。
enum Clearability: Equatable, Sendable { case clearable, readOnly }

/// 清理结果。readOnly 类别受控拒绝（不 throw，不删文件）。
enum ClearResult: Equatable, Sendable {
    case cleared(Int64)      // 实际清除的缓存文件字节，不含控制元数据
    case rejectedReadOnly
}

/// 扫描结果。失败封装在 outcome 内以保留快照语义，refresh 不 throw。
enum ScanOutcome: Equatable, Sendable {
    case success(StorageSnapshot)   // 全量成功
    case partial(StorageSnapshot)   // 部分类别 .failed，快照仍可用（含 failed 标记）
    case cancelled
}

/// 清理失败错误。readOnly 不通过此表达（统一走 `.rejectedReadOnly`）。
enum ClearError: Error, Sendable { case coordination, io, unknown }

/// 存储扫描与清理接口。
/// 标 `@MainActor` 与实现一致，消除 sync requirement 的跨隔离风险。
@MainActor
protocol StorageAccounting: AnyObject {
    /// 最后完整成功快照（先显，原子整体）；仅 `refresh` 返回 `.success` 时更新；
    /// `.partial`/`.cancelled` 作为当前结果展示但不覆盖此值；nil 表示从未完整成功。
    var lastSuccessfulSnapshot: StorageSnapshot? { get async }

    /// 后台单飞扫描：返回明确 `ScanOutcome`（失败封装在 outcome 内以保留快照语义，不 throw）。
    func refresh() async -> ScanOutcome

    func cancel()

    func clearability(of category: StorageCategory) -> Clearability
    func clear(category: StorageCategory) async throws -> ClearResult
}

// MARK: - 缓存清理协调 seams（图片 + 音频）

/// `StorageAccounting` 与 `ImageDiskCache` 之间的清理协调 seam。
///
/// 用于注入迟到写 barrier（epoch/generation）与受控清理，使扫描清理服务可测、
/// 不依赖 `ImageDiskCache.shared` 单例固定目录。生产由 `ImageDiskCache` 实现，
/// 测试可注入 mock 验证 epoch 丢弃逻辑。
protocol ImageCacheClearing: Sendable {
    /// 当前写入 epoch；清理时递增，clear 前在途迟到 write 命中旧 epoch 被丢弃。
    func currentWriteEpoch() async -> UInt64
    /// 受控清理：递归清空图片文件，保留目录与 `.cache_version` 等控制元数据，
    /// 递增 epoch，返回实际清除的图片文件字节（不含控制元数据）。
    func clearAllCoordinated() async throws -> Int64
}

/// 协调音频缓存清理与实际占用计量。
/// 容量依据清单 cachedBytes，而非稀疏文件逻辑长度；清理由同一缓存实例执行。
/// 未注入实现时清理抛出协调错误，存在的目录标记计量失败，避免报告虚假的零占用。
protocol AudioCacheClearing: Sendable {
    /// 音频缓存根目录（生产 `Caches/neiro/audio`），供测量与清理边界对齐。
    var rootURL: URL { get }
    /// 受控清空全部音频缓存数据文件，返回实际清除字节（不含清单/控制元数据）。
    func clearAllCoordinated() async throws -> Int64
    /// 当前已缓存字节：基于 manifests.cachedBytes 饱和求和（`totalCachedBytes` 可抛版本），
    /// **非稀疏数据文件逻辑长度**。 单数据文件 + `seek(toOffset:)` Range 写会产生稀疏文件，
    /// 逻辑长度可能大于已缓存字节；清单损坏的清理由实现负责，计量错误须向上传播。
    func currentCachedBytes() async throws -> Int64
}

// MARK: - 存储扫描路径配置与测量 seam

/// 已知沙盒目录的绑定路径（SwiftData store URL 由 `swiftDataStoreURLResolver` 解析）。
/// 路径可选：生产标准 Caches/ApplicationSupport 解析失败时对应类别为 nil，
/// 扫描时返回 `.failed`（不创建 fallback sentinel 目录，不静默显示 missing/0）。
/// `temporaryFiles` 始终绑定整个 `NSTemporaryDirectory`。
/// `audioCache`：生产绑定 `Caches/neiro/audio`（与 `AudioDiskCache.rootURL` 对齐）；
/// 目录不存在由扫描返回 `.missing`（真实 0），不主动创建。
struct StoragePaths: Sendable {
    let imageCache: URL?
    let audioCache: URL?
    let temporaryFiles: URL?
    let avatarUserData: URL?
    let subtitleUserData: URL?

    init(imageCache: URL?, audioCache: URL?, temporaryFiles: URL?,
         avatarUserData: URL?, subtitleUserData: URL? = nil) {
        self.imageCache = imageCache
        self.audioCache = audioCache
        self.temporaryFiles = temporaryFiles
        self.avatarUserData = avatarUserData
        self.subtitleUserData = subtitleUserData
    }
}

/// 目录测量 seam：按 category 决定排除策略（仅 imageCache 排除 `.cache_version` 等控制元数据，
/// tmp/avatar/subtitle 隐藏常规文件也计入）。默认实现见 `defaultMeasureDirectory(at:category:)`。
/// `throws` 用于传递 `CancellationError`（大目录递归扫描中途取消），其他错误由调用方映射 `.failed`。
typealias DirectoryMeasurer = @Sendable (URL, StorageCategory) async throws -> CategoryMeasurement

/// SwiftData 测量 seam：传入 store URL 解析器返回测量状态。默认实现见 `defaultMeasureSwiftData(_:)`。
typealias SwiftDataMeasurer = @Sendable (@Sendable () -> URL?) async throws -> CategoryMeasurement

// MARK: - 存储扫描/清理服务实现

/// 在 MainActor 汇总沙盒存储快照，并将递归扫描与清理交给后台任务。
/// 仅完整成功时更新最近成功快照；取消与部分失败独立返回，只读类别拒绝清理。
/// 测量与清理接口可注入，清理后重新扫描核实结果。
@MainActor
final class StorageAccountingService: StorageAccounting {

    private let paths: StoragePaths
    /// SwiftData store URL 解析（生产默认解析 `Application Support/default.store`；解析失败返回 nil）。
    private let swiftDataStoreURLResolver: @Sendable () -> URL?
    /// 图片缓存清理协调 seam（生产默认 `ImageDiskCache.shared`）。
    private let imageCacheClearing: ImageCacheClearing
    /// 音频缓存清理协调 seam（生产默认 nil；集成层由 `AudioDiskCacheClearingAdapter` 实现，
    /// NeiroApp 经 `.environment(\.audioCacheClearing)` 注入 StorageView，后者重建 `productionDefault(audioCacheClearing:)`）。
    /// 无协调接口时 clear(.audioCache) 抛 ClearError.coordination。
    private let audioCacheClearing: AudioCacheClearing?
    private let temporaryStorageClearing: TemporaryStorageClearing?
    private let now: @Sendable () -> Date
    private let measureDirectory: DirectoryMeasurer
    private let measureSwiftData: SwiftDataMeasurer

    /// 仅 `refresh` 返回 `.success` 时更新；`.partial`/`.cancelled` 不覆盖。
    private(set) var lastSuccessfulSnapshot: StorageSnapshot? = nil

#if DEBUG
    /// 测试 seam：复用者进入 `await existing.value` 前调用，供测试确定性门闩（生产不设）。
    /// 仅 DEBUG 暴露，避免 Release 模块暴露无业务用途的 internal 可变闭包。
    internal var onReuserSuspended: (@Sendable () async -> Void)? = nil

    /// 测试 seam：clear 复用者进入 `await existing.value` 前调用，供并发 clear 测试确定性门闩（生产不设）。
    internal var onClearReuserSuspended: (@Sendable () async -> Void)? = nil
#endif

    /// 单飞任务：并发 `refresh` 复用同一扫描任务，不重复发起。
    private var inflight: Task<ScanOutcome, Never>? = nil

    /// 当前 inflight task 所属 generation（创建时记录）；复用者 await 后比较此值与 `scanGeneration`，
    /// 失效统一返回 `.cancelled`，使创建者与所有复用者语义一致（不收旧 success/partial）。
    private var inflightGeneration: UInt64 = 0

    /// 单调扫描 generation：`cancel`/`clear` 递增使旧 generation 失效。
    /// 旧 task 即便迟到完成（不协作取消）也因 `generation != scanGeneration` 不清 inflight、
    /// 不覆盖 `lastSuccessfulSnapshot`，防止迟到旧快照覆盖清理后新快照。
    private var scanGeneration: UInt64 = 0

    /// 按类别独立的 clear operation token：每类 clear 开始时递增各自槽位，`forcedRescan` 仅校验
    /// 对应类别 token，不受普通 `cancel`（仅递增 `scanGeneration`）或其他类别 clear 影响。
    private var clearOperationTokens: [StorageCategory: UInt64] = [:]

    /// clear 进行中计数：任意类别 clear 进行中时 >0，阻塞外部 `refresh`（返回 `.cancelled`），
    /// 防止外部扫描产生可被复核误用的中间态；clear 复核改走独立 `forcedRescan`。
    private var clearBarrierCount: Int = 0
    private var isClearing: Bool { clearBarrierCount > 0 }

    /// 按类别的 clear 单飞任务：同类别并发 `clear` 复用同一 Task；各可清类别独立槽位。
    /// Task 仅执行 perform，由 owner 与复用者 await 后经 `finishClearIfCurrent(category:id:)` 幂等释放屏障。
    private var clearTasks: [StorageCategory: Task<ClearResult, Error>] = [:]

    /// 按类别的当前 clear 单飞操作 id（owner 创建时递增分配）；`finishClearIfCurrent` 仅当传入 id
    /// 仍等于该类别 `activeClearIDs[category]` 时清 barrier/task，防止旧 owner 清新 barrier。
    private var activeClearIDs: [StorageCategory: UInt64] = [:]

    private var nextClearIDValue: UInt64 = 0

    /// 跨类别 clear 串行门闩：不同类别 clear 须排队，不并发扫描。
    /// 同类别仍复用 single-flight（`clearTasks[category]`）；不同类别等待当前 clear 完成再启动，
    /// 防止两个类别的 `forcedRescan`（全快照扫描）交错导致先开始后结束的旧快照覆盖另一类更新结果。
    private var crossCategoryClearBusy: Bool = false
    /// 跨类别 clear 等待者：当前 clear 完成后唤醒一个，使排队类别串行成为 owner。
    private var crossCategoryClearWaiters: [CheckedContinuation<Void, Never>] = []

    /// 最近一次非取消的扫描快照，包含部分成功结果；取消时保留已有快照。
    private(set) var currentSnapshot: StorageSnapshot? = nil

    init(paths: StoragePaths,
         swiftDataStoreURLResolver: @escaping @Sendable () -> URL?,
         imageCacheClearing: ImageCacheClearing,
         audioCacheClearing: AudioCacheClearing? = nil,
         temporaryStorageClearing: TemporaryStorageClearing? = nil,
         now: @escaping @Sendable () -> Date = { Date.now },
         measureDirectory: @escaping DirectoryMeasurer = { url, category in
             try await StorageAccountingService.defaultMeasureDirectory(at: url, category: category)
         },
         measureSwiftData: @escaping SwiftDataMeasurer = { resolver in
             try await StorageAccountingService.defaultMeasureSwiftData(resolver)
         }) {
        self.paths = paths
        self.swiftDataStoreURLResolver = swiftDataStoreURLResolver
        self.imageCacheClearing = imageCacheClearing
        self.audioCacheClearing = audioCacheClearing
        self.temporaryStorageClearing = temporaryStorageClearing
        self.now = now
        self.measureDirectory = measureDirectory
        self.measureSwiftData = measureSwiftData
    }

    // MARK: - 生产默认构造

    /// 使用标准缓存、应用支持与临时目录；系统目录不可解析时保留失败，不伪造替代路径。
    /// 音频计量和清理需注入协调接口，不能用稀疏文件长度代替有效缓存量。
    static func productionDefault(imageCacheClearing: ImageCacheClearing = ImageDiskCache.shared,
                                  audioCacheClearing: AudioCacheClearing? = nil) -> StorageAccountingService {
        let fm = FileManager.default
        let caches = try? fm.url(for: .cachesDirectory, in: .userDomainMask,
                                  appropriateFor: nil, create: true)
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        let paths = resolveProductionPaths(cachesURL: caches, appSupportURL: appSupport)
        return StorageAccountingService(
            paths: paths,
            swiftDataStoreURLResolver: defaultSwiftDataStoreURL,
            imageCacheClearing: imageCacheClearing,
            audioCacheClearing: audioCacheClearing,
            temporaryStorageClearing: paths.temporaryFiles.map { TemporaryStorageCleaner.production(root: $0) },
            measureDirectory: { url, category in
                let measurement = try await defaultMeasureDirectory(at: url, category: category)
                guard category == .temporaryFiles else { return measurement }
                let networkBytes = Int64(URLCache.shared.currentDiskUsage)
                switch measurement {
                case .value(let bytes):
                    let (total, overflow) = bytes.addingReportingOverflow(networkBytes)
                    return overflow ? .failed("网络与临时缓存计量溢出") : .value(total)
                case .missing: return .value(networkBytes)
                case .failed: return measurement
                }
            })
    }

    /// 保留无法解析的路径为 nil，不主动创建缓存目录；音频路径须与 AudioDiskCache 对齐。
    static func resolveProductionPaths(cachesURL: URL?,
                                       appSupportURL: URL?) -> StoragePaths {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
        return StoragePaths(
            imageCache: cachesURL?.appendingPathComponent("neiro/images", isDirectory: true),
            audioCache: cachesURL?.appendingPathComponent("neiro/audio", isDirectory: true),
            temporaryFiles: tmp,
            avatarUserData: appSupportURL?.appendingPathComponent("Avatars", isDirectory: true),
            subtitleUserData: appSupportURL.map { SubtitleLibraryPaths.directory(in: $0) })
    }

    /// 生产默认 SwiftData store URL，并具备真机沙盒候选文件兼容嗅探。
    static let defaultSwiftDataStoreURL: @Sendable () -> URL? = {
        let fm = FileManager.default
        guard let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let defaultStore = appSupport.appendingPathComponent("default.store", isDirectory: false)
        if fm.fileExists(atPath: defaultStore.path) { return defaultStore }
        let candidates = ["default.sqlite", "Neiro.store", "Neiro.sqlite", "Model.sqlite"]
        for name in candidates {
            let u = appSupport.appendingPathComponent(name, isDirectory: false)
            if fm.fileExists(atPath: u.path) { return u }
        }
        if let files = try? fm.contentsOfDirectory(at: appSupport, includingPropertiesForKeys: nil) {
            let stores = files.filter { $0.pathExtension == "store" || $0.pathExtension == "sqlite" }
            if let first = stores.first { return first }
        }
        return defaultStore
    }

    // MARK: - 扫描

    func refresh() async -> ScanOutcome {
        // clear 期间不启动普通扫描，防外部 refresh 产生中间态被 clear 复核复用
        if isClearing { return .cancelled }
        if let existing = inflight {
            // 复用者须记录该 task 所属 generation，await 后比较；失效统一返回 .cancelled，
            // 使创建者与所有复用者语义一致（不收旧 success/partial）。
            let inflightGen = inflightGeneration
#if DEBUG
            if let hook = onReuserSuspended { await hook() }
#endif
            let outcome = await existing.value
            guard inflightGen == scanGeneration else { return .cancelled }
            // 幂等 apply：复用者可能先于创建者恢复，须在返回 success/partial 前确保快照已同步可见。
            // applyOutcome 对同一 outcome 幂等（设置同一 snap），创建者路径也会 apply，双重安全。
            applyOutcome(outcome)
            return outcome
        }
        let generation = scanGeneration
        let paths = self.paths
        let resolver = self.swiftDataStoreURLResolver
        let measureDir = self.measureDirectory
        let measureSD = self.measureSwiftData
        let audioCacheMeasurer = makeAudioCacheMeasurer()
        let nowFn = self.now
        let task = Task.detached(priority: .utility) { () -> ScanOutcome in
            await Self.scan(paths: paths,
                            measureDirectory: measureDir,
                            measureSwiftData: measureSD,
                            audioCacheMeasurer: audioCacheMeasurer,
                            swiftDataResolver: resolver,
                            now: nowFn)
        }
        inflight = task
        inflightGeneration = generation
        let outcome = await task.value
        // 仅当前 generation 可清 inflight / 更新快照：
        // 若期间 cancel/clear 递增了 scanGeneration，旧 task 迟到完成不污染新状态。
        if generation == scanGeneration {
            inflight = nil
            applyOutcome(outcome)
            return outcome
        }
        // 旧 generation：不把旧 success/partial 交给调用方，统一返回 .cancelled
        return .cancelled
    }

    /// 将扫描结果应用到 `currentSnapshot`（含 partial）与 `lastSuccessfulSnapshot`（仅 success）。
    /// `.cancelled` 不更新任一快照。创建者路径与 `forcedRescan` 共用此更新逻辑。
    private func applyOutcome(_ outcome: ScanOutcome) {
        switch outcome {
        case .success(let snap):
            currentSnapshot = snap
            lastSuccessfulSnapshot = snap
        case .partial(let snap):
            currentSnapshot = snap
            // partial 不覆盖 lastSuccessfulSnapshot（保持先显语义）
        case .cancelled:
            break
        }
    }

    /// 使旧 generation 失效：递增 generation（旧 task 完成不再清槽/覆盖）、cancel 旧 task、清槽位。
    /// `cancel`/`clear` 调用，以防迟到旧 task 覆盖清理后新快照或复用已失效任务。
    private func invalidateInflight() {
        scanGeneration &+= 1
        inflight?.cancel()
        inflight = nil
    }

    /// 清理专属强制复核扫描：绕过 single-flight，不存入 `inflight`，
    /// 用 per-category `clearOperationTokens[category]`（非 `scanGeneration`）检查，不受普通 `cancel`
    /// 与另一类 clear 影响。clear 成功/失败后调用以独立扫描复核实际磁盘状态（不信任 clear 内部自报）。
    private func forcedRescan(category: StorageCategory, token: UInt64) async -> ScanOutcome {
        let paths = self.paths
        let resolver = self.swiftDataStoreURLResolver
        let measureDir = self.measureDirectory
        let measureSD = self.measureSwiftData
        let audioCacheMeasurer = makeAudioCacheMeasurer()
        let nowFn = self.now
        let task = Task.detached(priority: .utility) { () -> ScanOutcome in
            await Self.scan(paths: paths,
                            measureDirectory: measureDir,
                            measureSwiftData: measureSD,
                            audioCacheMeasurer: audioCacheMeasurer,
                            swiftDataResolver: resolver,
                            now: nowFn)
        }
        let outcome = await task.value
        // per-category token 检查：一类 clear 不影响另一类复核 apply
        if token == (clearOperationTokens[category] ?? 0) {
            applyOutcome(outcome)
        }
        return outcome
    }

    /// 构造音频缓存计量闭包：有 seam 走 `currentCachedBytes`（基于 manifests.cachedBytes，
    /// **非稀疏文件逻辑长度**）；无 seam 时目录不存在→`.missing`，目录存在→`.failed`（无法可靠计量，
    /// 不按稀疏文件 size 伪精确）。取消错误重新 throw，其他错误→`.failed`。
    /// 在 @MainActor 上下文提取 seam/路径后返回 @Sendable 闭包，供 nonisolated `scan` 使用。
    private func makeAudioCacheMeasurer() -> @Sendable () async throws -> CategoryMeasurement {
        let clearer = self.audioCacheClearing
        let audioPath = self.paths.audioCache
        return {
            if let clearer = clearer {
                do {
                    return .value(try await clearer.currentCachedBytes())
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    return .failed("音频缓存计量失败：\(error.localizedDescription)")
                }
            } else {
                return try await StorageAccountingService.unreliableAudioCacheMeasurement(at: audioPath)
            }
        }
    }

    func cancel() {
        invalidateInflight()
    }

    // MARK: - 清理

    func clearability(of category: StorageCategory) -> Clearability {
        switch category {
        case .imageCache, .audioCache:
            return .clearable
        case .temporaryFiles:
            return temporaryStorageClearing == nil ? .readOnly : .clearable
        case .avatarUserData, .swiftDataHistory, .subtitleUserData:
            return .readOnly
        }
    }

    func clear(category: StorageCategory) async throws -> ClearResult {
        switch category {
        case .imageCache:
            return try await performClearSingleFlight(category: .imageCache) {
                try await self.performImageCacheClear()
            }
        case .audioCache:
            return try await performClearSingleFlight(category: .audioCache) {
                try await self.performAudioCacheClear()
            }
        case .temporaryFiles:
            guard temporaryStorageClearing != nil else { return .rejectedReadOnly }
            return try await performClearSingleFlight(category: .temporaryFiles) {
                try await self.performTemporaryStorageClear()
            }
        case .avatarUserData, .swiftDataHistory, .subtitleUserData:
            return .rejectedReadOnly
        }
    }

    /// 按类别的 clear 单飞调度：同类别并发复用同一清理 Task；跨类别通过串行门闩排队启动，
    /// 防止多类 `forcedRescan` 全快照交错覆盖。成功与失败均通过 `finishClearIfCurrent` 幂等释放屏障。
    private func performClearSingleFlight(category: StorageCategory,
                                         perform: @escaping @MainActor () async throws -> ClearResult) async throws -> ClearResult {
        // 同类别单飞：复用进行中的同类别 clear（task 存在意味着 crossCategoryClearBusy=true，
        // 由其 owner 串行持有）。
        if let existing = clearTasks[category] {
            // await 前捕获当前操作 id；await 后即使新 clear 已启动，finishClearIfCurrent
            // 仅当 id 仍匹配时清槽，不会误清新 barrier。
            let capturedID = activeClearIDs[category]
#if DEBUG
            if let hook = onClearReuserSuspended { await hook() }
#endif
            // 成功/失败都幂等 finish——复用者 await 失败也须释放 barrier，
            // 否则 barrier 永久占用、残留失败 Task，后续 refresh/clear 卡死。
            defer { if let id = capturedID { finishClearIfCurrent(category: category, id: id) } }
            return try await existing.value
        }
        // 跨类别串行：若其他类别 clear 正在进行，排队等待其完成后再成为 owner。
        // 不同类别的 forcedRescan 不并发，避免交错全快照覆盖。
        while crossCategoryClearBusy {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                crossCategoryClearWaiters.append(c)
            }
            // 唤醒后重新检查：同类别可能已被另一等待者成为 owner；若是则复用。
            if let existing = clearTasks[category] {
                let capturedID = activeClearIDs[category]
                defer { if let id = capturedID { finishClearIfCurrent(category: category, id: id) } }
                return try await existing.value
            }
        }
        // owner 路径：同步分配新操作 id 并置 barrier，立即拒绝普通 refresh，独占跨类别串行门闩。
        crossCategoryClearBusy = true
        nextClearIDValue &+= 1
        let clearID = nextClearIDValue
        activeClearIDs[category] = clearID
        clearBarrierCount += 1
        // 调用方等到任务完成再清槽，避免清理结果尚未返回就开放新操作。
        let task = Task { @MainActor [self] in
            try await perform()
        }
        clearTasks[category] = task
        // 成功/失败都幂等 finish——perform 抛错时也须释放 barrier，
        // 否则 barrier 永久占用、残留失败 Task，后续 refresh/clear 卡死。
        defer {
            finishClearIfCurrent(category: category, id: clearID)
            releaseCrossCategoryClearGate()
        }
        return try await task.value
    }

    /// 释放跨类别串行门闩并唤醒一个排队等待者（串行，一次一个成为 owner）。
    /// task 存在意味着 busy=true，故唤醒的等待者不会在 busy 仍 true 时成为 owner；
    /// 若等待者唤醒后走同类别复用路径（防御），finishClearIfCurrent 已释放该类 barrier，
    /// 不会死锁。
    private func releaseCrossCategoryClearGate() {
        crossCategoryClearBusy = false
        if let waiter = crossCategoryClearWaiters.first {
            crossCategoryClearWaiters.removeFirst()
            waiter.resume()
        }
    }

    /// 幂等收口 clear 单飞：仅当传入 `id` 仍为该类别当前 `activeClearIDs[category]` 时清 barrier/task。
    /// owner 与复用者 await 后都调用；先恢复者完成收口，后恢复者幂等跳过。
    /// 任何调用者返回 .cleared 前 barrier 已结束，故返回后立即新 clear 能启动新操作。
    private func finishClearIfCurrent(category: StorageCategory, id: UInt64) {
        if activeClearIDs[category] == id {
            clearTasks[category] = nil
            activeClearIDs[category] = nil
            if clearBarrierCount > 0 { clearBarrierCount -= 1 }
        }
    }

    /// imageCache 清理 owner 逻辑：失效旧扫描、递增 token、清理、强制复核验证。
    /// 由 `clear` 的 owner Task 调用；barrier 已由单飞调度置位，由 `finishClearIfCurrent` 结束。
    private func performImageCacheClear() async throws -> ClearResult {
        // 先使旧 generation 失效，防迟到旧扫描覆盖清理后新快照（竞态）
        invalidateInflight()
        // per-category token：image/audio 独立，一类 clear 不使另一类复核失效（token 隔离）
        clearOperationTokens[.imageCache, default: 0] &+= 1
        let token = clearOperationTokens[.imageCache] ?? 0
        let clearedBytes: Int64
        do {
            clearedBytes = try await imageCacheClearing.clearAllCoordinated()
        } catch {
            // 删除可能部分完成，失败时也须重新扫描，再传播原错误。
            _ = await forcedRescan(category: .imageCache, token: token)
            throw ClearError.io
        }
        // clear 成功后强制复核（绕过 single-flight）：不信任 clear 内部自报， 以独立递归扫描 measurements[.imageCache] 验证为 .value(0)。
        // forcedRescan 用 per-category token，不受外部 cancel 与另一类 clear 影响。
        let verify = await forcedRescan(category: .imageCache, token: token)
        switch verify {
        case .success(let snap), .partial(let snap):
            if case .value(0) = snap.measurements[.imageCache] {
                // imageCache 明确为 0：清理成功。 applyOutcome 已在 forcedRescan 内调用：
                // .success 更新 lastSuccessfulSnapshot+currentSnapshot； .partial 仅更新 currentSnapshot（保留 lastSuccessful 先显语义）。
                return .cleared(clearedBytes)
            } else {
                throw ClearError.coordination
            }
        case .cancelled:
            throw ClearError.coordination
        }
    }

    /// audioCache 清理 owner 逻辑：经 `AudioCacheClearing` seam 真实清理 + 强制复核验证 .value(0)。
    /// 缺少协调接口时抛 ClearError.coordination。
    /// 集成层由 `AudioDiskCacheClearingAdapter`（包装 `AudioDiskCache`）注入。
    private func performAudioCacheClear() async throws -> ClearResult {
        guard let clearer = audioCacheClearing else {
            // 缺少协调接口无法安全清理；外层调度负责释放已设置的屏障。
            throw ClearError.coordination
        }
        // 先使旧 generation 失效，防迟到旧扫描覆盖清理后新快照（竞态）
        invalidateInflight()
        clearOperationTokens[.audioCache, default: 0] &+= 1
        let token = clearOperationTokens[.audioCache] ?? 0
        let clearedBytes: Int64
        do {
            clearedBytes = try await clearer.clearAllCoordinated()
        } catch {
            // clear 失败也强制复核实际磁盘状态，再 throw
            _ = await forcedRescan(category: .audioCache, token: token)
            throw ClearError.io
        }
        // clear 成功后强制复核：以独立扫描 measurements[.audioCache] 验证为 .value(0)。
        let verify = await forcedRescan(category: .audioCache, token: token)
        switch verify {
        case .success(let snap), .partial(let snap):
            if case .value(0) = snap.measurements[.audioCache] {
                return .cleared(clearedBytes)
            } else {
                throw ClearError.coordination
            }
        case .cancelled:
            throw ClearError.coordination
        }
    }

    // MARK: - 扫描核心（nonisolated，跑在 detached task）

    private func performTemporaryStorageClear() async throws -> ClearResult {
        guard let cleaner = temporaryStorageClearing else { throw ClearError.coordination }
        invalidateInflight()
        clearOperationTokens[.temporaryFiles, default: 0] &+= 1
        let token = clearOperationTokens[.temporaryFiles] ?? 0
        let removed: Int64
        do {
            removed = try await cleaner.clearExpired()
        } catch {
            _ = await forcedRescan(category: .temporaryFiles, token: token)
            throw ClearError.io
        }
        let outcome = await forcedRescan(category: .temporaryFiles, token: token)
        switch outcome {
        case .success(let snapshot), .partial(let snapshot):
            switch snapshot.measurements[.temporaryFiles] {
            case .value, .missing: return .cleared(removed)
            default: throw ClearError.coordination
            }
        case .cancelled: throw ClearError.coordination
        }
    }

    /// 遍历已知沙盒类别，返回原子 `ScanOutcome`。
    /// 路径为 nil（生产标准目录解析失败）→ 该类 `.failed`（不创建 fallback 目录）。
    /// 每个目录边界检查 `Task.isCancelled`；measurer throw `CancellationError`（大目录递归中途取消）
    /// → 立即返回 `.cancelled`（不映射 `.failed`）；其他错误 → 该类 `.failed` → `.partial`。
    /// `measurements` 必含全部类别（缺 key 由 `aggregate` 视 failed → partial）。
    /// `measuredAt` 在扫描完成构造快照时取 `now`（非开始时刻），反映完成时间。
    /// `.audioCache` 不走 `measureDirectory`（稀疏文件逻辑长度不可靠），由 `audioCacheMeasurer`
    /// 经 `AudioCacheClearing.currentCachedBytes` seam 计量（无 seam 时走 `unreliableAudioCacheMeasurement`）。
    nonisolated static func scan(paths: StoragePaths,
                                 measureDirectory: @escaping DirectoryMeasurer,
                                 measureSwiftData: @escaping SwiftDataMeasurer,
                                 audioCacheMeasurer: @escaping @Sendable () async throws -> CategoryMeasurement,
                                 swiftDataResolver: @escaping @Sendable () -> URL?,
                                 now: @escaping @Sendable () -> Date) async -> ScanOutcome {
        var measurements: [StorageCategory: CategoryMeasurement] = [:]
        var hadFailed = false

        if Task.isCancelled { return .cancelled }
        let image = try? await measureCategoryOrCancel(.imageCache, url: paths.imageCache, measurer: measureDirectory)
        guard let image else { return .cancelled }
        measurements[.imageCache] = image
        if case .failed = image { hadFailed = true }
        if Task.isCancelled { return .cancelled }

        // audioCache 走 seam 计量（稀疏文件逻辑长度不可靠），不走 measureDirectory。
        let audio = try? await audioCacheMeasurer()
        guard let audio else { return .cancelled }
        measurements[.audioCache] = audio
        if case .failed = audio { hadFailed = true }
        if Task.isCancelled { return .cancelled }

        let temp = try? await measureCategoryOrCancel(.temporaryFiles, url: paths.temporaryFiles, measurer: measureDirectory)
        guard let temp else { return .cancelled }
        measurements[.temporaryFiles] = temp
        if case .failed = temp { hadFailed = true }
        if Task.isCancelled { return .cancelled }

        let avatar = try? await measureCategoryOrCancel(.avatarUserData, url: paths.avatarUserData, measurer: measureDirectory)
        guard let avatar else { return .cancelled }
        measurements[.avatarUserData] = avatar
        if case .failed = avatar { hadFailed = true }
        if Task.isCancelled { return .cancelled }

        let swiftData = try? await measureSwiftDataOrCancel(swiftDataResolver, measurer: measureSwiftData)
        guard let swiftData else { return .cancelled }
        measurements[.swiftDataHistory] = swiftData
        if case .failed = swiftData { hadFailed = true }
        if Task.isCancelled { return .cancelled }

        let subtitle = try? await measureCategoryOrCancel(.subtitleUserData, url: paths.subtitleUserData, measurer: measureDirectory)
        guard let subtitle else { return .cancelled }
        measurements[.subtitleUserData] = subtitle
        if case .failed = subtitle { hadFailed = true }
        if Task.isCancelled { return .cancelled }

        let snapshot = StorageSnapshot(measuredAt: now(), measurements: measurements)
        return hadFailed ? .partial(snapshot) : .success(snapshot)
    }

    /// 单类测量辅助：路径为 nil → `.failed`（生产标准目录解析失败，不创建 fallback）；
    /// measurer throw `CancellationError` → 重新 throw 由 `scan` 捕获返回 `.cancelled`；
    /// 其他错误 → `.failed`（受控错误摘要）。返回 nil 仅在取消时（供 `try?` 判定）。
    nonisolated static func measureCategoryOrCancel(_ category: StorageCategory,
                                                     url: URL?,
                                                     measurer: DirectoryMeasurer) async throws -> CategoryMeasurement {
        guard let url = url else {
            return .failed("\(category.rawValue) 路径不可用：标准沙盒目录解析失败")
        }
        do {
            return try await measurer(url, category)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return .failed("扫描失败：\(error.localizedDescription)")
        }
    }

    /// SwiftData 测量取消传递包装：measurer throw `CancellationError` → 重新 throw；
    /// 其他错误 → `.failed`。与 `measureCategoryOrCancel` 语义一致。
    nonisolated static func measureSwiftDataOrCancel(_ resolver: @escaping @Sendable () -> URL?,
                                                      measurer: SwiftDataMeasurer) async throws -> CategoryMeasurement {
        do {
            return try await measurer(resolver)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return .failed("扫描失败：\(error.localizedDescription)")
        }
    }

    /// 默认目录测量：递归扫描字节数。目录不存在 → `.missing`（真实 0，不创建）；
    /// 递归扫描 throw `CancellationError`（大目录中途取消）或其他错误 → 重新 throw，
    /// 由 `measureCategoryOrCancel` 分类（取消传递 `.cancelled`，其他映射 `.failed`）。
    /// 排除策略按 category：
    /// - `.imageCache` 用 `.skipsHiddenFiles` 排除 `.cache_version` 等控制元数据；
    /// - `.audioCache` **不走此路径**（由 `scan` 经 `audioCacheMeasurer`/seam 计量，
    /// 稀疏文件逻辑长度不可靠）；被调到时退回 `unreliableAudioCacheMeasurement`。
    /// - 临时文件、头像和字幕不跳过隐藏文件；字幕资产、索引与导入暂存一起计量。
    nonisolated static func defaultMeasureDirectory(at url: URL, category: StorageCategory) async throws -> CategoryMeasurement {
        if category == .audioCache {
            // 防御：scan 不应经 measureDirectory 测 audioCache，若被直接调用则回退不可靠兜底。
            return try await unreliableAudioCacheMeasurement(at: url)
        }
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            return .missing
        }
        let skipsHidden = (category == .imageCache)
        let bytes = try recursiveDirectoryBytes(at: url, skipsHiddenFiles: skipsHidden)
        return .value(bytes)
    }

    /// 无 seam 兜底音频计量：目录不存在 → `.missing`（真实 0）；目录存在 → `.failed`
    /// （无法可靠计量稀疏文件—— 单数据文件 + `seek(toOffset:)` Range 写产生稀疏文件，
    /// 逻辑长度远大于实际已缓存字节，**不能按 fileSize 伪精确**）。
    /// 集成层由 `AudioCacheClearing.currentCachedBytes` seam（`AudioDiskCacheClearingAdapter`）提供 manifests.cachedBytes 权威值。
    /// `url` 为 nil（标准沙盒目录解析失败）→ `.failed`，与 `measureCategoryOrCancel` 语义一致。
    nonisolated static func unreliableAudioCacheMeasurement(at url: URL?) async throws -> CategoryMeasurement {
        guard let url else {
            return .failed("audioCache 路径不可用：标准沙盒目录解析失败")
        }
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            return .missing
        }
        return .failed("audioCache 无法可靠计量：稀疏文件逻辑长度不代表已缓存字节，须注入 AudioCacheClearing seam")
    }

    /// 默认 SwiftData 测量：扫描 `resolver()` 所在目录及多账号隔离目录 `NeiroAccounts/*/` 中的主库与 sidecar（`.wal` / `.shm`）字节求和；
    /// resolver 返回 nil → `.failed`（无法解析，unknown，不扫父目录）；
    /// 目标主库与多账号隔离目录均未建库 → `.missing`（真实 0，container init 失败未建 store）；
    /// `resolver()` 指向的 store 若存在，则直接测量该路径及同级文件（兼顾单账号旧库与测试注入路径）；
    /// 若在应用支持目录下已启用多账号隔离目录，再汇总 `NeiroAccounts/*/` 中的各账号 `playback.sqlite`。
    nonisolated static func defaultMeasureSwiftData(_ resolver: @Sendable () -> URL?) async throws -> CategoryMeasurement {
        guard let storeURL = resolver() else {
            return .failed("无法解析 SwiftData store URL")
        }
        let fm = FileManager.default
        let parent = storeURL.deletingLastPathComponent()
        var storeRoots: [URL] = []

        if fm.fileExists(atPath: storeURL.path) {
            storeRoots.append(storeURL)
        } else if let files = try? fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil) {
            let candidates = files.filter { $0.pathExtension == "store" || $0.pathExtension == "sqlite" }
            if let match = candidates.first(where: { fm.fileExists(atPath: $0.path) }) {
                storeRoots.append(match)
            }
        }

        if let accountsDir = AccountStorageScope.accountsRootDirectory(base: parent),
           let accountFolders = try? fm.contentsOfDirectory(
                at: accountsDir,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
           ) {
            for folder in accountFolders {
                let scopedDB = folder.appendingPathComponent(AccountStorageScope.playbackDatabaseFileName, isDirectory: false)
                if fm.fileExists(atPath: scopedDB.path) {
                    storeRoots.append(scopedDB)
                }
            }
        }

        guard !storeRoots.isEmpty else {
            return .missing
        }

        var total: Int64 = 0
        for root in storeRoots {
            let storePath = root.path
            let walURL = URL(fileURLWithPath: storePath + "-wal")
            #if canImport(SQLite3)
            if fm.fileExists(atPath: walURL.path) {
                checkpointWALIfPossible(at: root)
            }
            #endif
            let candidates = [
                root,
                walURL,
                URL(fileURLWithPath: storePath + "-shm")
            ]
            for candidate in candidates {
                guard fm.fileExists(atPath: candidate.path) else { continue }
                do {
                    let values = try candidate.resourceValues(forKeys: [.fileSizeKey])
                    if let size = values.fileSize {
                        let (sum, overflow) = total.addingReportingOverflow(Int64(size))
                        if overflow { return .failed("SwiftData 文件大小累加溢出") }
                        total = sum
                    }
                } catch {
                    return .failed("读取 store 文件大小失败：\(error.localizedDescription)")
                }
            }
        }
        return .value(total)
    }

#if canImport(SQLite3)
    /// 测量前尝试合并归档 SQLite WAL 日志，消除过程流水日志带来的虚胖。
    nonisolated private static func checkpointWALIfPossible(at storeURL: URL) {
        var db: OpaquePointer?
        let openRC = sqlite3_open_v2(storeURL.path, &db, SQLITE_OPEN_READWRITE, nil)
        defer {
            if let db { sqlite3_close(db) }
        }
        guard openRC == SQLITE_OK, let db else { return }
        sqlite3_busy_timeout(db, 1000)
        _ = sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil)
    }
#endif

    /// 测量本地用户数据文件或目录的真实磁盘占用字节数；路径缺失时返回 0。
    nonisolated static func measureLocalUserFileBytes(at url: URL?) -> Int64 {
        guard let url else { return 0 }
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        if isDir.boolValue {
            return (try? recursiveDirectoryBytes(at: url, skipsHiddenFiles: false)) ?? 0
        }
        let values = try? url.resourceValues(forKeys: [.fileSizeKey])
        return Int64(values?.fileSize ?? 0)
    }

    /// 声音打点与拾遗胶囊存储目录的实际字节数（含多账号隔离目录与历史旧路径）。
    nonisolated static func measureSoundBookmarkBytes() -> Int64 {
        var total = measureLocalUserFileBytes(at: SoundBookmarkStore.defaultDirectory())
        total += measureMultiAccountFileBytes(fileName: AccountStorageScope.bookmarksFileName)
        return total
    }

    /// 本地导入音频库目录的实际字节数（独立于试听缓存，不计入可自动清理范围）。
    nonisolated static func measureLocalAudioLibraryBytes() -> Int64 {
        guard let root = LocalAudioLibraryStore.defaultRootDirectory(),
              FileManager.default.fileExists(atPath: root.path) else {
            return 0
        }
        return (try? recursiveDirectoryBytes(at: root, skipsHiddenFiles: false)) ?? 0
    }

    /// 作品画像元数据快照目录的实际字节数（含多账号隔离目录与历史旧路径）。
    nonisolated static func measureWorkMetadataBytes() -> Int64 {
        var total = measureLocalUserFileBytes(at: WorkMetadataSnapshotStore.defaultDirectory())
        total += measureMultiAccountFileBytes(fileName: AccountStorageScope.workMetadataFileName)
        return total
    }

    /// 统计外源及各自建服务器本地个人库账本（收藏、进度、歌单与目录曲目断点）实际占用字节。
    nonisolated static func measurePersonalLibraryBytes() -> Int64 {
        var total = measureExternalPersonalLibraryBytes()
        total += measureMultiAccountFileBytes(fileName: ExternalPersonalLibraryStore.selfHostedFileTreeFileName)
        return total
    }

    /// 统计外源统一隔离个人库的磁盘占用字节。
    nonisolated static func measureExternalPersonalLibraryBytes() -> Int64 {
        measureLocalUserFileBytes(at: ExternalPersonalLibraryStore.defaultExternalDirectory())
    }

    /// 统计指定自建服务器目录个人库账本的实际占用字节。
    nonisolated static func measureSelfHostedPersonalLibraryBytes(serverID: UUID) -> Int64 {
        let key = AccountStorageScope.selfHostedAccountKey(serverID: serverID)
        guard let dir = AccountStorageScope.scopeDirectory(forAccountKey: key) else { return 0 }
        let fileURL = dir.appendingPathComponent(ExternalPersonalLibraryStore.selfHostedFileTreeFileName, isDirectory: false)
        return measureLocalUserFileBytes(at: fileURL)
    }

    nonisolated private static func measureMultiAccountFileBytes(fileName: String) -> Int64 {
        guard let root = AccountStorageScope.accountsRootDirectory(),
              let contents = try? FileManager.default.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
              ) else { return 0 }
        var total: Int64 = 0
        for folder in contents {
            let fileURL = folder.appendingPathComponent(fileName, isDirectory: false)
            if FileManager.default.fileExists(atPath: fileURL.path) {
                total += measureLocalUserFileBytes(at: fileURL)
            }
        }
        return total
    }

    /// 递归求和目录下所有常规文件字节数。
    /// `skipsHiddenFiles` 仅 `.imageCache` 为真（排除 `.cache_version` 等控制元数据）；用户数据计入隐藏文件。
    /// `.audioCache` 不走此路径（稀疏文件逻辑长度不可靠，由 seam 计量）。
    /// 每 256 文件检查 `Task.isCancelled`：大目录中途取消 throw `CancellationError`（→ scan 返回 `.cancelled`），
    /// 避免大目录取消延迟。Int64 累加用 `addingReportingOverflow`：溢出 throw，不回绕负数。
    nonisolated private static func recursiveDirectoryBytes(at url: URL,
                                                            skipsHiddenFiles: Bool) throws -> Int64 {
        let fm = FileManager.default
        let resourceKeys: Set<URLResourceKey> = [.fileSizeKey, .isRegularFileKey]
        let options: FileManager.DirectoryEnumerationOptions = skipsHiddenFiles ? [.skipsHiddenFiles] : []
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: Array(resourceKeys),
            options: options) else {
            throw NSError(domain: "StorageAccounting", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "无法创建目录枚举器"])
        }
        var total: Int64 = 0
        var processed = 0
        for case let fileURL as URL in enumerator {
            if processed % 256 == 0, Task.isCancelled {
                throw CancellationError()
            }
            processed += 1
            let values = try fileURL.resourceValues(forKeys: resourceKeys)
            if values.isRegularFile == true, let size = values.fileSize {
                let (sum, overflow) = total.addingReportingOverflow(Int64(size))
                if overflow {
                    throw NSError(domain: "StorageAccounting", code: 2,
                                  userInfo: [NSLocalizedDescriptionKey: "字节累加溢出"])
                }
                total = sum
            }
        }
        return total
    }
}
