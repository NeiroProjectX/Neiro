import Foundation

// MARK: - 榜单维度

/// asmr.one 官方榜单周期。
///
/// rawValue 与响应 `rank[]` 中的 `term` 字段一致（day/week/month）。
/// 未知 term 值由 `RankEntry` 容错保留原字符串，但不会被这些枚举匹配，从而排除出榜。
enum RankingTerm: String, Codable, Equatable, CaseIterable, Sendable {
    case day, week, month
}

/// 榜单分类。`all` 全部、`voice` 人声。
///
/// rawValue 与响应 `rank[]` 中的 `category` 字段一致。
enum RankingCategory: String, Codable, Equatable, CaseIterable, Sendable {
    case all, voice
}

// MARK: - 排名记录

/// 作品在某个周期和分类下的排名记录。
/// 无效字段保留为空串或零，由筛选层排除，避免损坏条目拖垮整个作品池。
struct RankEntry: Codable, Equatable, Sendable {
    let term: String
    let category: String
    let rankDate: String
    let rank: Int

    enum CodingKeys: String, CodingKey {
        case term, category
        case rankDate = "rank_date"
        case rank
    }

    init(term: String, category: String, rankDate: String, rank: Int) {
        self.term = term
        self.category = category
        self.rankDate = rankDate
        self.rank = rank
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        term = (try? c.decode(String.self, forKey: .term)) ?? ""
        category = (try? c.decode(String.self, forKey: .category)) ?? ""
        rankDate = (try? c.decode(String.self, forKey: .rankDate)) ?? ""
        // 精确转换拒绝溢出和小数，避免 Int 强转崩溃或截断后产生错误排名。
        // 无效值归零，由筛选层排除。
        if let r = try? c.decode(Int.self, forKey: .rank) {
            rank = r
        } else if let r = try? c.decode(Double.self, forKey: .rank),
                  r.isFinite,
                  let intVal = Int(exactly: r) {
            rank = intVal
        } else {
            rank = 0
        }
    }
}

// MARK: - 带排名的作品

/// 作品及其排名记录，单条非法排名不会使整个作品池解码失败。
/// 缺失或非数组的排名字段按空列表处理，合法数组元素逐条保留。
struct RankedWork: Decodable, Equatable {
    let work: Work
    let ranks: [RankEntry]

    init(work: Work, ranks: [RankEntry] = []) {
        self.work = work
        self.ranks = ranks
    }

    init(from decoder: Decoder) throws {
        work = try Work(from: decoder)
        // 逐条解码并跳过损坏元素，避免一条排名影响其他有效记录。
        let c = try decoder.container(keyedBy: CodingKeys.self)
        var collected: [RankEntry] = []
        if var arr = try? c.nestedUnkeyedContainer(forKey: .ranks) {
            while arr.isAtEnd == false {
                if let elDecoder = try? arr.superDecoder(),
                   let entry = try? RankEntry(from: elDecoder) {
                    collected.append(entry)
                }
            }
        }
        ranks = collected
    }

    enum CodingKeys: String, CodingKey {
        case ranks = "rank"
    }
}

extension RankedWork {
    /// 选择指定周期与分类的最新有效排名，同日取最小名次。
    /// 非正排名或非法日期被忽略，无匹配记录返回 `nil`。
    func latestRank(for term: RankingTerm, category: RankingCategory) -> RankEntry? {
        let valid = ranks.filter {
            $0.term == term.rawValue
            && $0.category == category.rawValue
            && $0.rank > 0
            && Self.isValidISORankDate($0.rankDate)
        }
        guard !valid.isEmpty else { return nil }
        var best = valid[0]
        for entry in valid.dropFirst() {
            if Self.isMoreRecent(entry, best) { best = entry }
        }
        return best
    }

    /// 比较已通过日期校验的记录，较新日期优先，同日取较小名次。
    private static func isMoreRecent(_ a: RankEntry, _ b: RankEntry) -> Bool {
        if a.rankDate != b.rankDate { return a.rankDate > b.rankDate }
        return a.rank < b.rank
    }

    /// 严格验证真实的 ISO 日期，固定 UTC 保证结果不受本地时区影响。
    /// Calendar 会自动规范化非法日期，因此需回读年月日与输入逐项比较。
    static func isValidISORankDate(_ s: String) -> Bool {
        let parts = s.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3,
              parts[0].count == 4, parts[1].count == 2, parts[2].count == 2 else { return false }
        guard let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2]),
              y > 0, (1...12).contains(m), (1...31).contains(d) else { return false }
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        guard let date = c.date(from: DateComponents(year: y, month: m, day: d)) else { return false }
        let comps = c.dateComponents([.year, .month, .day], from: date)
        return comps.year == y && comps.month == m && comps.day == d
    }
}

// MARK: - 榜单响应

/// `/api/recommender/popular` 榜单响应。`works` 携带 `rank[]`，`pagination` 复用通用分页。
struct PopularRankingResponse: Decodable, Equatable {
    let works: [RankedWork]
    let pagination: Pagination

    enum CodingKeys: String, CodingKey {
        case works, pagination
    }
}

extension PopularRankingResponse {
    /// 按周期与分类生成榜单，保留每部作品自身最新的有效排名。
    ///
    /// 按日期降序、名次升序、作品 ID 升序排列；保留官方并列与跳号，避免跨日期过滤丢失作品。
    /// - Returns: 跨日期的有效榜单条目；无合法记录时返回空数组。
    func leaderboard(for term: RankingTerm, category: RankingCategory) -> [LeaderboardEntry] {
        // 重复作品 ID 必须确定性合并，避免响应顺序决定最终排名。
        var bestByWork: [Int: (work: Work, entry: RankEntry)] = [:]
        for rw in works {
            guard let best = rw.latestRank(for: term, category: category) else { continue }
            let candidate = (work: rw.work, entry: best)
            if let existing = bestByWork[rw.work.id] {
                if Self.isPreferred(candidate, over: existing) {
                    bestByWork[rw.work.id] = candidate
                }
            } else {
                bestByWork[rw.work.id] = candidate
            }
        }
        return bestByWork.values.map { pair in
            LeaderboardEntry(work: pair.work, rank: pair.entry.rank, rankDate: pair.entry.rankDate)
        }
        .sorted { lhs, rhs in
            if lhs.rankDate != rhs.rankDate { return lhs.rankDate > rhs.rankDate }
            if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
            return lhs.work.id < rhs.work.id
        }
    }

    /// 比较重复 `work.id` 的候选，保证合并结果不依赖 `works` 输入顺序。
    /// 日期更新优先；同日取更小 rank；两者都相同则按稳定 Work key 选择。
    private static func isPreferred(
        _ candidate: (work: Work, entry: RankEntry),
        over existing: (work: Work, entry: RankEntry)
    ) -> Bool {
        if candidate.entry.rankDate != existing.entry.rankDate {
            return candidate.entry.rankDate > existing.entry.rankDate
        }
        if candidate.entry.rank != existing.entry.rank {
            return candidate.entry.rank < existing.entry.rank
        }
        return stableWorkKey(candidate.work) < stableWorkKey(existing.work)
    }

    /// 排名完全相同的重复作品按标题和完整字段编码决胜，避免响应顺序影响结果。
    /// 编码失败时比较反射表示，保留确定的比较路径。
    private static func stableWorkKey(_ work: Work) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let encoded = (try? encoder.encode(work)).map { String(decoding: $0, as: UTF8.self) }
            ?? String(reflecting: work)
        return "\(work.title)\u{0}\(encoded)"
    }

    /// 当前榜单的最新排名日期，无结果时返回 `nil`，供界面动态显示。
    func latestRecordDate(for term: RankingTerm, category: RankingCategory) -> String? {
        leaderboard(for: term, category: category).first?.rankDate
    }

    /// 按日期降序分组，组内保持名次和作品 ID 的既有排序。
    func groupedLeaderboard(for term: RankingTerm, category: RankingCategory) -> [RankDateGroup] {
        let board = leaderboard(for: term, category: category)
        var groups: [RankDateGroup] = []
        var currentDate: String? = nil
        var currentEntries: [LeaderboardEntry] = []
        for entry in board {
            if entry.rankDate != currentDate {
                if let date = currentDate {
                    groups.append(RankDateGroup(rankDate: date, entries: currentEntries))
                }
                currentDate = entry.rankDate
                currentEntries = [entry]
            } else {
                currentEntries.append(entry)
            }
        }
        if let date = currentDate {
            groups.append(RankDateGroup(rankDate: date, entries: currentEntries))
        }
        return groups
    }
}

/// 榜单条目：作品 + 在指定 term+category 下的解析排名与 rank_date。
struct LeaderboardEntry: Equatable {
    let work: Work
    let rank: Int
    let rankDate: String
}

/// 同一排名日期的条目分组，保留榜单既有的名次与作品 ID 顺序。
struct RankDateGroup: Equatable {
    let rankDate: String
    let entries: [LeaderboardEntry]
}

// MARK: - 请求体契约

/// 热门榜单请求体；周期与分类由客户端筛选响应中的排名记录。
/// `keyword` 保留接口使用的单空格值。
struct PopularRankingRequest: Encodable, Equatable {
    let keyword: String
    let page: Int
    let pageSize: Int
    let subtitle: Int
    let localSubtitledWorks: [String]
    let withPlaylistStatus: [String]

    init(keyword: String = " ",
         page: Int = 1,
         pageSize: Int = 100,
         subtitle: Int = 0,
         localSubtitledWorks: [String] = [],
         withPlaylistStatus: [String] = []) {
        self.keyword = keyword
        self.page = page
        self.pageSize = pageSize
        self.subtitle = subtitle
        self.localSubtitledWorks = localSubtitledWorks
        self.withPlaylistStatus = withPlaylistStatus
    }
}
