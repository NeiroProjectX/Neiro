import Foundation
import SwiftData

/// 与数据删除原子持久化的 revision 门禁，防止迟到事件恢复已删除内容。
///
/// 删除和门禁在同一 `ModelContext.save` 中提交；更大的 revision 可重新写入。
/// 支持全局、作品及单次会话范围，使用独立键前缀避免冲突。
@Model final class PrivacyTombstone {
    @Attribute(.unique) var key: String
    /// 层级：`"history"` / `"session"` / `"checkpoint"` / `"session-id"`。
    var scope: String
    /// 作品 ID；nil 表示全局清理门禁（clearAll）或 session 级门禁。
    var workID: Int?
    /// 会话 ID；非 nil 表示 session 级删除门禁（deleteListeningSession 防迟到 tick/start/close 复活）。
    /// 声明默认值 `= nil` 确保 SwiftData 轻量迁移为旧 tombstone 行填充 nil。
    var sessionID: String? = nil
    /// 清理时的 revision（allocator 单调分配）；revision <= 此值的迟到写入丢弃。
    var revision: Int
    /// 创建时间（诊断用，不参与排序）。
    var createdAt: Date

    init(scope: String, workID: Int?, revision: Int, createdAt: Date, sessionID: String? = nil) {
        // 会话键使用独立前缀，避免与作品级或全局删除门禁发生碰撞。
        if let sessionID {
            self.key = "session-id:session:\(sessionID)"
        } else if let workID {
            self.key = "\(scope):work:\(workID)"
        } else {
            self.key = "\(scope):global"
        }
        self.scope = scope
        self.workID = workID
        self.sessionID = sessionID
        self.revision = revision
        self.createdAt = createdAt
    }
}
