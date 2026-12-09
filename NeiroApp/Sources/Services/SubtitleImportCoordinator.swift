import Foundation
import Observation

/// 字幕库持有完整导入任务；页面只显示进度，离开页面不改变任务生命周期。
@Observable
@MainActor
final class SubtitleImportCoordinator {
    typealias Lookup = @MainActor @Sendable (SubtitleLibraryStore, SubtitleWorkLookup.Progress?) async -> [String]

    enum Phase: Sendable {
        case extracting
        case processing
        case matching
    }

    private(set) var isRunning = false
    private(set) var isPartialStopped = false
    private(set) var isRateLimitedPaused = false
    private(set) var isCancelledPaused = false
    private(set) var statusMessage: String?
    private(set) var errorMessage: String?
    private var lookupProgress: String?
    @ObservationIgnored private unowned let library: SubtitleLibraryStore
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var lookupTask: Task<Void, Never>?

    init(library: SubtitleLibraryStore) { self.library = library }

    var phase: Phase? {
        guard isRunning else { return nil }
        if lookupTask != nil { return .matching }
        switch library.importPhase {
        case .processing: return .processing
        case .extracting, nil: return .extracting
        }
    }

    var progressFraction: Double? {
        guard isRunning, lookupTask == nil else { return nil }
        guard let total = library.importTotalCount, total > 0 else { return nil }
        return min(1, max(0, Double(library.importProcessedCount) / Double(total)))
    }

    var processedCount: Int { library.importProcessedCount }
    var totalCount: Int? { library.importTotalCount }

    var progress: String? {
        library.importProgress ?? lookupProgress ?? (isRunning ? "正在准备字幕任务…" : nil)
    }

    var hasPendingWorks: Bool {
        library.browseProjection.pendingLookupGroupCount > 0
    }

    @discardableResult
    func startImport(url: URL, api: AsmrAPI? = nil) -> Task<Void, Never>? {
        start(importURL: url, lookup: api.map(Self.lookup(using:)))
    }

    @discardableResult
    func startImport(url: URL, lookup: Lookup?) -> Task<Void, Never>? {
        start(importURL: url, lookup: lookup)
    }

    @discardableResult
    func resumeLookup(api: AsmrAPI) -> Task<Void, Never>? {
        start(importURL: nil, lookup: Self.lookup(using: api))
    }

    func cancel() {
        guard isRunning else { return }
        library.cancelImport()
        task?.cancel()
        lookupTask?.cancel()
    }

    private static func lookup(using api: AsmrAPI) -> Lookup {
        { library, progress in
            await SubtitleWorkLookup.resolvePending(in: library, api: api, progress: progress)
        }
    }

    private func start(importURL: URL?, lookup: Lookup?) -> Task<Void, Never>? {
        guard task == nil, lookupTask == nil, !library.isLoading, !library.isRemoving else { return nil }
        isRunning = true
        isPartialStopped = false
        isRateLimitedPaused = false
        isCancelledPaused = false
        statusMessage = nil
        errorMessage = nil
        let library = library
        // 任务在完成前保留库与协调器；完成后解除持有，不依赖某个 SwiftUI 页面。
        let operation = Task { [self, library] in
            defer {
                task = nil
                if lookupTask == nil { isRunning = false }
            }
            do {
                if let importURL {
                    let report = try await library.importArchive(url: importURL, preservePartialOnCancel: true)
                    if report.wasPartial {
                        isPartialStopped = true
                        statusMessage = nil
                        return
                    }
                    try Task.checkCancellation()
                    let pendingCount = library.browseProjection.pendingLookupGroupCount
                    // 百部以上大型字幕包由播放时按 RJ 实时匹配或用户手动触发，避免导入结束集中刷接口触发限流。
                    if let lookup, pendingCount > 0, pendingCount <= 100 {
                        if let lookupTask = startLookup(lookup, library: library) {
                            await lookupTask.value
                        }
                    }
                } else if let lookup {
                    if let lookupTask = startLookup(lookup, library: library) {
                        await lookupTask.value
                    }
                }
            } catch is CancellationError {
                isCancelledPaused = library.lastImportReport != nil
                statusMessage = library.lastImportReport == nil
                    ? "导入已取消" : "作品匹配已取消，已导入字幕仍保留"
            } catch {
                errorMessage = NetworkErrorText.message(for: error, fallback: "本地文件操作失败，请重试")
            }
        }
        task = operation
        return operation
    }

    @discardableResult
    private func startLookup(_ lookup: @escaping Lookup, library: SubtitleLibraryStore) -> Task<Void, Never>? {
        guard lookupTask == nil else { return nil }
        isRunning = true
        isRateLimitedPaused = false
        isCancelledPaused = false
        lookupProgress = "正在匹配字幕作品…"
        let operation = Task { @MainActor [weak self, library] in
            defer {
                self?.lookupProgress = nil
                self?.lookupTask = nil
                self?.isRunning = false
            }
            do {
                let issues = await lookup(library) { [weak self] message in
                    self?.lookupProgress = message
                }
                try Task.checkCancellation()
                let rateLimited = issues.contains { $0.contains("限流") }
                self?.isRateLimitedPaused = rateLimited
                self?.statusMessage = issues.isEmpty ? nil : issues.joined(separator: "\n")
            } catch is CancellationError {
                self?.isCancelledPaused = true
                self?.statusMessage = "作品匹配已取消，已导入字幕仍保留"
            } catch {
                self?.errorMessage = NetworkErrorText.message(for: error, fallback: "操作失败，请稍后重试")
            }
        }
        lookupTask = operation
        return operation
    }
}
