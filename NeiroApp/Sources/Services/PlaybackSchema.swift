import Foundation
import SwiftData

/// 播放数据的 SwiftData 版本化 schema 与迁移计划。
/// 通过 VersionedSchema 与 SchemaMigrationPlan 固化数据基线，支持跨版本安全迁移。
enum NeiroPlaybackSchemaV1: VersionedSchema {
    static var versionIdentifier: Schema.Version { Schema.Version(1, 0, 0) }

    static var models: [any PersistentModel.Type] {
        [PlaybackCheckpoint.self,
         WorkPlaybackHistory.self,
         ListeningSession.self,
         PrivacyTombstone.self]
    }
}

/// 当前生效的播放数据 schema。新增破坏性变更时在这里追加新版本。
enum NeiroPlaybackSchema {
    /// 最新版本；容器与迁移计划都从这里取，避免两处写死后不一致。
    static let current: any VersionedSchema.Type = NeiroPlaybackSchemaV1.self
}

enum NeiroPlaybackMigrationPlan: SchemaMigrationPlan {
    static var schemas: [any VersionedSchema.Type] {
        [NeiroPlaybackSchemaV1.self]
    }

    /// 目前没有任何跨版本迁移阶段：V1 是首个被固化的基线。
    static var stages: [MigrationStage] {
        []
    }
}

/// 播放数据容器的构建结果：区分「成功」与「打开失败」，不再把失败静默成 nil。
///
/// 调用方必须能在界面或诊断里表达「本地历史暂时不可用」，而不是让用户以为数据被删了。
struct PlaybackContainerBootstrap {
    let container: ModelContainer?
    /// 打开失败时的诊断文本；成功时为 nil。
    let failureDiagnostic: String?

    static func make(inMemory: Bool = false,
                     url: URL? = nil) -> PlaybackContainerBootstrap {
        let schema = Schema(NeiroPlaybackSchema.current.models)
        let configuration: ModelConfiguration
        if let url {
            configuration = ModelConfiguration(schema: schema, url: url)
        } else {
            configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: inMemory)
        }
        do {
            let container = try ModelContainer(for: schema,
                                               migrationPlan: NeiroPlaybackMigrationPlan.self,
                                               configurations: configuration)
            return PlaybackContainerBootstrap(container: container, failureDiagnostic: nil)
        } catch {
            return PlaybackContainerBootstrap(
                container: nil,
                failureDiagnostic: String(describing: error)
            )
        }
    }
}
