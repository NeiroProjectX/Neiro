import Foundation

/// 页面拥有选择，使用作品 ID 去重；翻页和排序不会替换已选作品。
struct ProgressManagementSelection {
    private(set) var works: [Int: Work] = [:]
    var ids: Set<Int> { Set(works.keys) }
    var selectedWorks: [Work] { works.values.sorted { $0.id < $1.id } }
    var count: Int { works.count }

    mutating func toggle(_ work: Work) {
        if works[work.id] != nil { works.removeValue(forKey: work.id) }
        else { works[work.id] = work }
    }
    mutating func selectPage(_ page: [Work]) {
        for work in page { works[work.id] = work }
    }
    mutating func remove(_ ids: Set<Int>) {
        for id in ids { works.removeValue(forKey: id) }
    }
    mutating func clear() { works.removeAll() }
}

struct ProgressBatchResult {
    var succeeded: Set<Int> = []
    var failures: [Int: String] = [:]
}

enum ProgressSelectionError: LocalizedError {
    case sessionChanged, listChanged
    var errorDescription: String? {
        switch self {
        case .sessionChanged: return "登录状态已变化，请重新选择"
        case .listChanged: return "列表在加载时发生变化，请重试全选"
        }
    }
}
