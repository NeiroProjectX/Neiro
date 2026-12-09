import Foundation
import SwiftData
import SwiftUI

/// Immutable checkpoint data captured before an asynchronous write; revisions order updates and clears.
struct PlaybackCheckpointSnapshot: Sendable {
    let workID: Int
    let trackHash: String       // 非空才写精确断点
    let trackTitle: String
    let position: Double
    let duration: Double
    let queueIndex: Int
    /// Monotonically increasing revision used to reject stale writes.
    let revision: Int
    /// Capture time for diagnostics; ordering relies on `revision` alone.
    let capturedAt: Date
}

/// Reads device-local checkpoints and delegates writes to the persistence store, including tombstone checks.
/// Missing writers disable writes. Signing out does not remove checkpoints.
actor PlaybackCheckpointStore {
    private(set) var diagnostics: String?
    private var container: ModelContainer?
    private let writer: PlaybackPersistenceStore?

    init(container: ModelContainer?, writer: PlaybackPersistenceStore?) {
        self.container = container
        self.writer = writer
        if container == nil {
            diagnostics = "断点存储未初始化：本地数据库不可用，断点功能已禁用"
        }
    }

    /// 切换账号后更新底层 SwiftData 容器，立即隔离后续断点读取。
    func switchContainer(_ newContainer: ModelContainer?) {
        self.container = newContainer
        if newContainer == nil {
            diagnostics = "断点存储未初始化：本地数据库不可用，断点功能已禁用"
        } else {
            diagnostics = nil
        }
    }

    /// Whether a SwiftData container is available for checkpoint reads.
    var isAvailable: Bool { container != nil }

    // MARK: - Writes

    /// Saves a checkpoint immediately for a significant playback event.
    func forceSave(snapshot: PlaybackCheckpointSnapshot) async {
        guard let writer else {
            diagnostics = "断点写入失败：writer 未注入（fail-closed）"
            return
        }
        _ = await writer.applyCheckpointWrite(snapshot: snapshot)
    }

    /// Saves a checkpoint after the caller's periodic-write throttle allows it.
    func periodicSave(snapshot: PlaybackCheckpointSnapshot) async {
        guard let writer else {
            diagnostics = "断点写入失败：writer 未注入（fail-closed）"
            return
        }
        _ = await writer.applyCheckpointWrite(snapshot: snapshot)
    }

    /// Writes a checkpoint; true includes updates rejected as stale, and false indicates a write failure.
    func saveCheckpoint(snapshot: PlaybackCheckpointSnapshot) async -> Bool {
        guard let writer else {
            diagnostics = "断点写入失败：writer 未注入（fail-closed）"
            return false
        }
        let status = await writer.applyCheckpointWrite(snapshot: snapshot)
        return status != .failed
    }

    /// Clears a checkpoint; true includes clears rejected as stale, and false indicates a write failure.
    func clearCheckpoint(workID: Int, trackHash: String, revision: Int) async -> Bool {
        guard let writer else {
            diagnostics = "断点清理失败：writer 未注入（fail-closed）"
            return false
        }
        let status = await writer.applyCheckpointClear(workID: workID, trackHash: trackHash, revision: revision)
        return status != .failed
    }

    /// Clears a completed track's checkpoint without changing server-side listening state.
    func clearIfCompleted(workID: Int, trackHash: String, revision: Int) async {
        guard let writer else {
            diagnostics = "断点清理失败：writer 未注入（fail-closed）"
            return
        }
        _ = await writer.applyCheckpointClear(workID: workID, trackHash: trackHash, revision: revision)
    }

    // MARK: - Reads

    /// Fetches an exact work and track match; missing storage, an empty hash, or a read failure returns nil.
    /// The returned value is a detached snapshot: the model context dies with this call.
    func fetch(workID: Int, trackHash: String) -> PlaybackCheckpointRecord? {
        guard let container else { return nil }
        guard !trackHash.isEmpty else { return nil }
        let key = "\(workID)|\(trackHash)"
        let context = ModelContext(container)
        var descriptor = FetchDescriptor<PlaybackCheckpoint>(
            predicate: #Predicate { $0.key == key }
        )
        descriptor.fetchLimit = 1
        do {
            guard let checkpoint = try context.fetch(descriptor).first else { return nil }
            return PlaybackCheckpointRecord(checkpoint)
        } catch {
            diagnostics = "断点读取失败：\(error.localizedDescription)"
            return nil
        }
    }

    /// Fetches the most recently updated checkpoint for a work.
    /// Callers must still match the track hash before resuming; titles are not a safe fallback.
    func fetchLatest(workID: Int) -> PlaybackCheckpointRecord? {
        guard let container else { return nil }
        let context = ModelContext(container)
        var descriptor = FetchDescriptor<PlaybackCheckpoint>(
            predicate: #Predicate { $0.workID == workID },
            sortBy: [.init(\.updatedAt, order: .reverse)]
        )
        descriptor.fetchLimit = 1
        do {
            guard let checkpoint = try context.fetch(descriptor).first else { return nil }
            return PlaybackCheckpointRecord(checkpoint)
        } catch {
            diagnostics = "断点读取失败：\(error.localizedDescription)"
            return nil
        }
    }
}

// MARK: - 环境键

private struct CheckpointStoreKey: EnvironmentKey {
    static let defaultValue: PlaybackCheckpointStore? = nil
}

extension EnvironmentValues {
    var checkpointStore: PlaybackCheckpointStore? {
        get { self[CheckpointStoreKey.self] }
        set { self[CheckpointStoreKey.self] = newValue }
    }
}
