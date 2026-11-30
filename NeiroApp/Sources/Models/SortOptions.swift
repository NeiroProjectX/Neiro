import Foundation

/// 作品列表排序字段，对应 asmr.one `/api/works` 的 `order` 参数。
enum WorkOrder: String, CaseIterable, Identifiable {
    case release
    case rating
    case userRating
    case nsfw
    case dlCount
    case price
    case rateAverage2dp
    case reviewCount
    case id
    case createdAt
    case random

    var id: String { rawValue }

    /// 映射到接口排序字段，枚举名称与服务器字段不一定一致。
    var apiValue: String {
        switch self {
        case .rating:        return "rate_average_2dp"
        case .userRating:    return "rating"
        case .dlCount:       return "dl_count"
        case .rateAverage2dp:return "rate_average_2dp"
        case .reviewCount:   return "review_count"
        case .createdAt:     return "create_date"
        case .release, .price, .id, .random, .nsfw:
            return rawValue
        }
    }

    var label: String {
        switch self {
        case .release:         return "发布日期"
        case .rating:          return "评分"
        case .userRating:      return "我的评价"
        case .nsfw:            return "年龄分级"
        case .dlCount:         return "销量"
        case .price:           return "价格"
        case .rateAverage2dp:  return "评分"
        case .reviewCount:     return "评论数"
        case .id:              return "ID"
        case .createdAt:       return "添加日期"
        case .random:          return "随机"
        }
    }

    /// 选择列表使用字段名，排序按钮可进一步显示当前方向。
    var menuLabel: String { label }

    /// 供排序界面使用，排除仅为解码兼容保留的等价评分字段。
    static let displayCases: [WorkOrder] = [
        .id, .random, .rating, .dlCount, .price, .reviewCount, .nsfw, .userRating, .release, .createdAt
    ]

    /// 随机接口忽略 sort；其余排序字段支持两个方向。
    var supportsDirection: Bool { self != .random }

    var requiresAccount: Bool { self == .userRating }

    func normalizedSort(_ sort: WorkSort) -> WorkSort {
        supportsDirection ? sort : .desc
    }

    func sortOnSelection(from sort: WorkSort) -> WorkSort {
        self == .nsfw ? .asc : normalizedSort(sort)
    }

    func displayLabel(sort: WorkSort) -> String {
        guard self == .nsfw else { return label }
        return sort == .asc ? "全年龄" : "成人向"
    }
}

/// 生成与上一批不同的随机种子；不同批次的作品仍可能重叠。
enum WorkRandomSeed {
    static let range = 1...1_000_000_000

    static func next(after previous: Int) -> Int {
        precondition(range.contains(previous))
        let candidate = Int.random(in: range.lowerBound..<range.upperBound)
        return candidate >= previous ? candidate + 1 : candidate
    }
}

/// 排序方向。
enum WorkSort: String, CaseIterable, Identifiable {
    case asc, desc
    var id: String { rawValue }
    var label: String { self == .asc ? "升序" : "降序" }
}
