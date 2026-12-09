import Foundation
import SwiftUI

struct SubtitleWorkPage {
    let number: Int
    let totalPages: Int
    let range: Range<Int>

    init(itemCount: Int, page: Int, pageSize: Int) {
        let count = max(0, itemCount), size = max(1, pageSize)
        totalPages = max(1, count / size + (count % size == 0 ? 0 : 1))
        number = min(max(1, page), totalPages)
        let start = (number - 1) * size
        range = start..<(start + min(size, count - start))
    }
}

enum SubtitleWorkFilter: Equatable {
    case all
    case sourceID(String)
    case invalid

    init(query: String) {
        if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { self = .all }
        else if let sourceID = SubtitleRJ.normalized(query) { self = .sourceID(sourceID) }
        else { self = .invalid }
    }

    var sourceID: String? {
        if case .sourceID(let value) = self { return value }
        return nil
    }
}

enum SubtitleWorkAssociationFilter: String, CaseIterable, Identifiable {
    case all, unassociated, associated

    var id: String { rawValue }
    /// 界面文案：`Text` 只有拿到 `LocalizedStringKey` 才会查 `Localizable.strings`。
    var title: LocalizedStringKey {
        switch self {
        case .all: return "全部"
        case .unassociated: return "待关联"
        case .associated: return "已关联"
        }
    }

    func includes(_ folder: SubtitleWorkFolder) -> Bool {
        switch self {
        case .all: return true
        case .associated: return folder.isFullyAssociated
        case .unassociated: return !folder.isFullyAssociated
        }
    }
}

/// 选择固定在来源组；翻页、检索和作品重新关联不会把新来源加入选择。
struct SubtitleWorkSelection {
    private(set) var groupIDs: Set<String> = []

    func isSelected(_ folder: SubtitleWorkFolder) -> Bool {
        !folder.groupIDs.isEmpty && folder.groupIDs.isSubset(of: groupIDs)
    }

    func isPartiallySelected(_ folder: SubtitleWorkFolder) -> Bool {
        !isSelected(folder) && !folder.groupIDs.isDisjoint(with: groupIDs)
    }

    func workCount(in folders: [SubtitleWorkFolder]) -> Int {
        folders.reduce(0) { $0 + ($1.groupIDs.isDisjoint(with: groupIDs) ? 0 : 1) }
    }

    mutating func toggle(_ folder: SubtitleWorkFolder) {
        if isSelected(folder) { groupIDs.subtract(folder.groupIDs) }
        else { groupIDs.formUnion(folder.groupIDs) }
    }

    mutating func select(_ folders: [SubtitleWorkFolder]) {
        for folder in folders { groupIDs.formUnion(folder.groupIDs) }
    }

    mutating func reconcile(with folders: [SubtitleWorkFolder]) {
        groupIDs.formIntersection(folders.lazy.flatMap(\.groupIDs))
    }

    mutating func remove(_ groups: Set<String>) { groupIDs.subtract(groups) }
    mutating func clear() { groupIDs.removeAll() }
}

struct SubtitleWorkRemovalScope {
    let groupIDs: Set<String>
    let entryIDs: Set<String>
    let workCount: Int
    let fileCount: Int
}
