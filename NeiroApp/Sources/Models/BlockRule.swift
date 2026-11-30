import Foundation
import SwiftUI

enum BlockKind: String, Codable, CaseIterable, Identifiable {
    case work, tag, circle, voiceActor

    var id: String { rawValue }

    /// 原始文案。也用作 `BlocklistStore` 的持久化默认名称，因此保持 `String`。
    var displayName: String { localizationKey }

    /// 语言表的键（中文原文）。需要 `String` 的场合由此解析。
    var localizationKey: String {
        switch self {
        case .work: return "作品"
        case .tag: return "标签"
        case .circle: return "社团"
        case .voiceActor: return "声优"
        }
    }

    /// 查表用的键。`Text(displayName)` 走 `String` 重载，不会翻译。
    var localizedKey: LocalizedStringKey { LocalizedStringKey(localizationKey) }

    /// 已翻译的名称，供 `String` 通道（插值、无障碍标签）使用。
    var localizedDisplayName: String { NeiroLocalization.string(localizationKey) }
}

/// 实体规则优先使用 ID；只有手输或缺少有效 ID 的规则才使用精确名称。
/// 作品可同时保留 API ID 和真实 RJ，两个标识任一命中即可。
struct BlockRule: Codable, Identifiable, Equatable {
    let id: UUID
    let kind: BlockKind
    let entityID: String?
    let sourceID: String?
    let name: String?
    let displayName: String
    let addedAt: Date

    static func normalizedName(_ value: String) -> String {
        value.precomposedStringWithCompatibilityMapping
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
            .precomposedStringWithCanonicalMapping
    }

    /// 规范化明确提供的真实番号，不从 API work ID 合成 RJ。
    static func normalizedRJ(_ value: String?) -> String? {
        guard let value else { return nil }
        let raw = value.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard raw.hasPrefix("RJ") else { return nil }
        let digits = raw.dropFirst(2)
        guard [6, 8].contains(digits.count),
              digits.utf8.allSatisfy({ (48...57).contains($0) }),
              let number = Int(digits), number > 0 else { return nil }
        return "RJ" + String(repeating: "0", count: 8 - digits.count) + String(digits)
    }
}

enum BlocklistError: Error, LocalizedError, Equatable {
    case invalidInput(String)
    case capacityReached(Int)
    case unsupportedVersion(Int)
    case unreadableStorage(String)

    var errorDescription: String? {
        switch self {
        case .invalidInput(let reason): return reason
        case .capacityReached(let limit): return "最多保存 \(limit) 条屏蔽规则，请先删除不需要的规则。"
        case .unsupportedVersion(let version): return "无法读取版本 \(version) 的屏蔽规则，原数据已保留。"
        case .unreadableStorage(let reason): return "屏蔽规则无法读取，已暂停修改并保留原数据：\(reason)"
        }
    }
}
