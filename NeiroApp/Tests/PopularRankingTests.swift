import XCTest
@testable import Neiro

/// 官方榜单解码与筛选测试，使用 JSON 构造 Work 以覆盖真实解码路径。
/// 覆盖周期与分类组合、每件作品最新记录、日期分组、稳定排序及请求体契约。
/// 损坏排名项应局部忽略；无效日期、非正或无法无损转换的 rank 不得入榜。
final class PopularRankingTests: XCTestCase {

    // MARK: - JSON 构造辅助

    private func rank(_ term: String, _ category: String, _ date: String, _ pos: Int) -> String {
        "{\"term\":\"\(term)\",\"category\":\"\(category)\",\"rank_date\":\"\(date)\",\"rank\":\(pos)}"
    }

    /// 原样插入 rank 数值，以覆盖浮点、溢出与非整数输入。
    private func rankRaw(_ term: String, _ category: String, _ date: String, _ rankValue: String) -> String {
        "{\"term\":\"\(term)\",\"category\":\"\(category)\",\"rank_date\":\"\(date)\",\"rank\":\(rankValue)}"
    }

    private func workJSON(id: Int, title: String, rankArray: String) -> String {
        "{\"id\":\(id),\"title\":\"\(title)\",\"rank\":\(rankArray)}"
    }

    private func response(works: [String],
                          pagination: String = "{\"currentPage\":1,\"pageSize\":100,\"totalCount\":10}") -> String {
        "{\"works\":[\(works.joined(separator: ","))],\"pagination\":\(pagination)}"
    }

    private func decode(_ json: String) throws -> PopularRankingResponse {
        try JSONDecoder().decode(PopularRankingResponse.self, from: Data(json.utf8))
    }

    // MARK: - day/week/month × all/voice 筛选

    func testDayAllLeaderboardSortedByRankAscending() throws {
        let json = response(works: [
            workJSON(id: 1, title: "W1", rankArray: "[\(rank("day", "all", "2024-01-10", 3))]"),
            workJSON(id: 2, title: "W2", rankArray: "[\(rank("day", "all", "2024-01-10", 1))]"),
            workJSON(id: 3, title: "W3", rankArray: "[\(rank("day", "all", "2024-01-10", 2))]")
        ])
        let board = try decode(json).leaderboard(for: .day, category: .all)
        XCTAssertEqual(board.map(\.work.id), [2, 3, 1])
        XCTAssertEqual(board.map(\.rank), [1, 2, 3])
    }

    func testWeekAllLeaderboard() throws {
        let json = response(works: [
            workJSON(id: 10, title: "A", rankArray: "[\(rank("week", "all", "2024-01-07", 2))]"),
            workJSON(id: 11, title: "B", rankArray: "[\(rank("week", "all", "2024-01-07", 1))]")
        ])
        let board = try decode(json).leaderboard(for: .week, category: .all)
        XCTAssertEqual(board.map(\.work.id), [11, 10])
    }

    func testMonthAllLeaderboard() throws {
        let json = response(works: [
            workJSON(id: 20, title: "M1", rankArray: "[\(rank("month", "all", "2024-01-01", 1))]"),
            workJSON(id: 21, title: "M2", rankArray: "[\(rank("month", "all", "2024-01-01", 2))]")
        ])
        let board = try decode(json).leaderboard(for: .month, category: .all)
        XCTAssertEqual(board.map(\.work.id), [20, 21])
    }

    func testDayVoiceLeaderboard() throws {
        let json = response(works: [
            workJSON(id: 30, title: "V1", rankArray: "[\(rank("day", "voice", "2024-01-10", 2))]"),
            workJSON(id: 31, title: "V2", rankArray: "[\(rank("day", "voice", "2024-01-10", 1))]")
        ])
        let board = try decode(json).leaderboard(for: .day, category: .voice)
        XCTAssertEqual(board.map(\.work.id), [31, 30])
    }

    func testWeekVoiceAndMonthVoice() throws {
        let json = response(works: [
            workJSON(id: 40, title: "X", rankArray: "[\(rank("week", "voice", "2024-01-07", 1)),\(rank("month", "voice", "2024-01-01", 2))]"),
            workJSON(id: 41, title: "Y", rankArray: "[\(rank("week", "voice", "2024-01-07", 2)),\(rank("month", "voice", "2024-01-01", 1))]")
        ])
        let res = try decode(json)
        XCTAssertEqual(res.leaderboard(for: .week, category: .voice).map(\.work.id), [40, 41])
        XCTAssertEqual(res.leaderboard(for: .month, category: .voice).map(\.work.id), [41, 40])
    }

    // MARK: - 最新 rank_date 选择

    func testLatestRankDateSelectedForSameTermCategory() throws {
        // 同一 work 同 day/all 有两条记录：旧日期 rank 5，新日期 rank 2 → 取新日期 rank 2
        let json = response(works: [
            workJSON(id: 1, title: "W", rankArray: "[\(rank("day", "all", "2024-01-10", 5)),\(rank("day", "all", "2024-01-15", 2))]")
        ])
        let board = try decode(json).leaderboard(for: .day, category: .all)
        XCTAssertEqual(board.count, 1)
        XCTAssertEqual(board[0].rank, 2)
        XCTAssertEqual(board[0].rankDate, "2024-01-15")
    }

    func testOlderDateWorkKeptNotExcluded() throws {
        // 保留全部 work 各自最新记录，不做全局日期过滤。
        // work1 2024-01-15 rank=3，work2 2024-01-10 rank=1 → 两者都保留，按 date 降序 [work1, work2]。
        let json = response(works: [
            workJSON(id: 1, title: "W1", rankArray: "[\(rank("day", "all", "2024-01-15", 3))]"),
            workJSON(id: 2, title: "W2", rankArray: "[\(rank("day", "all", "2024-01-10", 1))]")
        ])
        let board = try decode(json).leaderboard(for: .day, category: .all)
        XCTAssertEqual(board.map(\.work.id), [1, 2])
        XCTAssertEqual(board.map(\.rank), [3, 1])
        XCTAssertEqual(board[0].rankDate, "2024-01-15")
        XCTAssertEqual(board[1].rankDate, "2024-01-10")
    }

    // MARK: - 排除与确定性

    func testWorkWithoutMatchingTermCategoryExcluded() throws {
        let json = response(works: [
            workJSON(id: 1, title: "W", rankArray: "[\(rank("day", "all", "2024-01-10", 1))]")
        ])
        XCTAssertTrue(try decode(json).leaderboard(for: .week, category: .all).isEmpty)
    }

    func testWorkWithNoRankArrayExcludedFromAllLeaderboards() throws {
        let json = response(works: [
            workJSON(id: 1, title: "W", rankArray: "[]")
        ])
        XCTAssertTrue(try decode(json).leaderboard(for: .day, category: .all).isEmpty)
        XCTAssertTrue(try decode(json).leaderboard(for: .month, category: .voice).isEmpty)
    }

    func testEmptyWorksResponseLeaderboardEmpty() throws {
        let json = response(works: [])
        XCTAssertTrue(try decode(json).leaderboard(for: .day, category: .all).isEmpty)
    }

    func testEqualRankTiebreakByWorkIdAscending() throws {
        let json = response(works: [
            workJSON(id: 5, title: "W5", rankArray: "[\(rank("day", "all", "2024-01-10", 1))]"),
            workJSON(id: 3, title: "W3", rankArray: "[\(rank("day", "all", "2024-01-10", 1))]"),
            workJSON(id: 4, title: "W4", rankArray: "[\(rank("day", "all", "2024-01-10", 1))]")
        ])
        let board = try decode(json).leaderboard(for: .day, category: .all)
        XCTAssertEqual(board.map(\.work.id), [3, 4, 5])
    }

    // MARK: - tolerant 解码

    func testUnknownTermAndCategoryIgnoredNotBreakingPool() throws {
        let json = response(works: [
            workJSON(id: 1, title: "W1", rankArray: "[\(rank("day", "all", "2024-01-10", 1))]"),
            workJSON(id: 2, title: "W2", rankArray: "[\(rank("year", "asmr", "2024-01-10", 1))]")
        ])
        let res = try decode(json)
        XCTAssertEqual(res.works.count, 2)
        let board = res.leaderboard(for: .day, category: .all)
        XCTAssertEqual(board.map(\.work.id), [1])
    }

    func testMissingRankFieldDefaultsToEmpty() throws {
        let json = "{\"works\":[{\"id\":1,\"title\":\"W\"}],\"pagination\":{\"currentPage\":1,\"pageSize\":100,\"totalCount\":0}}"
        let res = try decode(json)
        XCTAssertEqual(res.works.count, 1)
        XCTAssertTrue(res.works[0].ranks.isEmpty)
        XCTAssertTrue(res.leaderboard(for: .day, category: .all).isEmpty)
    }

    func testRankFieldNotArrayDefaultsToEmpty() throws {
        let json = response(works: [
            workJSON(id: 1, title: "W", rankArray: "\"unexpected\"")
        ])
        let res = try decode(json)
        XCTAssertEqual(res.works.count, 1)
        XCTAssertTrue(res.works[0].ranks.isEmpty)
    }

    func testBadRankDateToleratedAsString() throws {
        // 解码保留坏日期字符串，筛选阶段再拒绝无效日期。
        let json = response(works: [
            workJSON(id: 1, title: "W", rankArray: "[\(rank("day", "all", "not-a-date", 1))]")
        ])
        let res = try decode(json)
        XCTAssertEqual(res.works[0].ranks.count, 1)
        XCTAssertEqual(res.works[0].ranks[0].rankDate, "not-a-date")
        // rank_date 非法 → 该记录被忽略不入榜；此 work 该组合无合法日期 → 不入榜
        XCTAssertTrue(res.leaderboard(for: .day, category: .all).isEmpty)
    }

    func testMixedGoodAndBadRankEntriesKeepGoodOnes() throws {
        let json = "{\"works\":[{\"id\":1,\"title\":\"W\",\"rank\":[{\"term\":123,\"category\":\"all\",\"rank_date\":\"2024-01-10\",\"rank\":9},{\"term\":\"day\",\"category\":\"all\",\"rank_date\":\"2024-01-10\",\"rank\":2}]}],\"pagination\":{\"currentPage\":1,\"pageSize\":100,\"totalCount\":1}}"
        let res = try decode(json)
        XCTAssertEqual(res.works[0].ranks.count, 2)
        let board = res.leaderboard(for: .day, category: .all)
        XCTAssertEqual(board.count, 1)
        XCTAssertEqual(board[0].rank, 2)
    }

    // MARK: - 缺失/非数值/<=0 rank 不得入榜（过滤）

    func testMissingRankNumberDecodesZeroButFilteredFromBoard() throws {
        // rank 数字缺失 → 解码为 0（tolerant 不抛错）→ 筛选层过滤不入榜
        let json = "{\"works\":[{\"id\":1,\"title\":\"W\",\"rank\":[{\"term\":\"day\",\"category\":\"all\",\"rank_date\":\"2024-01-10\"}]}],\"pagination\":{\"currentPage\":1,\"pageSize\":100,\"totalCount\":1}}"
        let res = try decode(json)
        XCTAssertEqual(res.works.count, 1)
        XCTAssertEqual(res.works[0].ranks.count, 1)
        XCTAssertEqual(res.works[0].ranks[0].rank, 0)
        XCTAssertTrue(res.leaderboard(for: .day, category: .all).isEmpty)
    }

    func testNonPositiveRankFilteredFromBoard() throws {
        // rank=0 与 rank=-5 均不入榜
        let json = response(works: [
            workJSON(id: 1, title: "W1", rankArray: "[\(rank("day", "all", "2024-01-10", 0))]"),
            workJSON(id: 2, title: "W2", rankArray: "[\(rank("day", "all", "2024-01-10", -5))]")
        ])
        let res = try decode(json)
        XCTAssertEqual(res.works[0].ranks[0].rank, 0)
        XCTAssertEqual(res.works[1].ranks[0].rank, -5)
        XCTAssertTrue(res.leaderboard(for: .day, category: .all).isEmpty)
    }

    func testOnlyInvalidRankEntriesExcludeWorkButValidOneEnters() throws {
        // work1 全是 rank<=0 → 不入榜；work2 有合法 rank=3 → 入榜
        let json = response(works: [
            workJSON(id: 1, title: "Bad", rankArray: "[\(rank("day", "all", "2024-01-10", 0)),\(rank("day", "all", "2024-01-11", -2))]"),
            workJSON(id: 2, title: "Good", rankArray: "[\(rank("day", "all", "2024-01-10", 3))]")
        ])
        let board = try decode(json).leaderboard(for: .day, category: .all)
        XCTAssertEqual(board.map(\.work.id), [2])
        XCTAssertEqual(board[0].rank, 3)
    }

    // MARK: - Double→Int 安全转换（finite/范围/整数性）

    func testRankOverflowDoubleFilteredFromBoard() throws {
        // 极大有限 Double 超出 Int 范围，应过滤且不触发运行时 trap。
        let json = response(works: [
            workJSON(id: 1, title: "W", rankArray: "[\(rankRaw("day", "all", "2024-01-10", "1e300"))]")
        ])
        let res = try decode(json)
        XCTAssertEqual(res.works[0].ranks.count, 1)
        XCTAssertEqual(res.works[0].ranks[0].rank, 0)
        XCTAssertTrue(res.leaderboard(for: .day, category: .all).isEmpty)
    }

    func testRankNonIntegerDoubleFilteredFromBoard() throws {
        // 非整数排名应过滤，不得静默截断为 1。
        let json = response(works: [
            workJSON(id: 1, title: "W", rankArray: "[\(rankRaw("day", "all", "2024-01-10", "1.5"))]")
        ])
        let res = try decode(json)
        XCTAssertEqual(res.works[0].ranks[0].rank, 0)
        XCTAssertTrue(res.leaderboard(for: .day, category: .all).isEmpty)
    }

    func testRankIntegerDoubleAccepted() throws {
        // 3.0：finite、在 Int 范围内且为整数 → Int(exactly: 3.0) 返回 3 → rank=3 → 入榜
        let json = response(works: [
            workJSON(id: 1, title: "W", rankArray: "[\(rankRaw("day", "all", "2024-01-10", "3.0"))]")
        ])
        let board = try decode(json).leaderboard(for: .day, category: .all)
        XCTAssertEqual(board.count, 1)
        XCTAssertEqual(board[0].rank, 3)
    }

    func testRankHugeIntegerOverflowFilteredFromBoard() throws {
        // 20 位整数超出 Int 范围，即使可解码为有限 Double 也不得入榜。
        let json = response(works: [
            workJSON(id: 1, title: "W", rankArray: "[\(rankRaw("day", "all", "2024-01-10", "99999999999999999999"))]")
        ])
        let res = try decode(json)
        XCTAssertEqual(res.works[0].ranks[0].rank, 0)
        XCTAssertTrue(res.leaderboard(for: .day, category: .all).isEmpty)
    }

    func testRankValidIntegerWithOverflowSiblingKeepsValid() throws {
        // 同 work 两条：一条溢出 Double（1e300 rank=0 被过滤），一条合法 rank=2 → 入榜取 rank=2
        let json = response(works: [
            workJSON(id: 1, title: "W", rankArray: "[\(rankRaw("day", "all", "2024-01-10", "1e300")),\(rank("day", "all", "2024-01-10", 2))]")
        ])
        let board = try decode(json).leaderboard(for: .day, category: .all)
        XCTAssertEqual(board.count, 1)
        XCTAssertEqual(board[0].rank, 2)
    }

    // MARK: - 非法/空 rank_date 不胜过合法 ISO 日期 + 确定兜底

    func testInvalidRankDateDoesNotBeatValidISO() throws {
        // 同 work 同 day/all：非法日期 rank=1 vs 合法日期 rank=5 → 合法日期胜，取 rank=5
        let json = response(works: [
            workJSON(id: 1, title: "W", rankArray: "[\(rank("day", "all", "not-a-date", 1)),\(rank("day", "all", "2024-01-10", 5))]")
        ])
        let board = try decode(json).leaderboard(for: .day, category: .all)
        XCTAssertEqual(board.count, 1)
        XCTAssertEqual(board[0].rank, 5)
        XCTAssertEqual(board[0].rankDate, "2024-01-10")
    }

    func testEmptyRankDateDoesNotBeatValidISO() throws {
        // 空 rank_date rank=1 vs 合法 rank=5 → 合法胜
        let json = response(works: [
            workJSON(id: 1, title: "W", rankArray: "[\(rank("day", "all", "", 1)),\(rank("day", "all", "2024-01-10", 5))]")
        ])
        let board = try decode(json).leaderboard(for: .day, category: .all)
        XCTAssertEqual(board[0].rank, 5)
        XCTAssertEqual(board[0].rankDate, "2024-01-10")
    }

    func testRolledRankDateTreatedAsInvalid() throws {
        // 2024-02-30 是非法日期（2 月无 30 日）→ 不胜过合法 2024-01-10
        let json = response(works: [
            workJSON(id: 1, title: "W", rankArray: "[\(rank("day", "all", "2024-02-30", 1)),\(rank("day", "all", "2024-01-10", 5))]")
        ])
        let board = try decode(json).leaderboard(for: .day, category: .all)
        XCTAssertEqual(board[0].rank, 5)
        XCTAssertEqual(board[0].rankDate, "2024-01-10")
    }

    func testAllInvalidRankDateExcludedFromBoard() throws {
        // 该组合所有匹配记录的 rank_date 均非法/空 → 该组合不入榜（不再兜底取最小 rank）
        // 空 rank_date rank=5 vs 非法 2024-02-30 rank=2 → 两者均被忽略，board 空
        let json = response(works: [
            workJSON(id: 1, title: "W", rankArray: "[\(rank("day", "all", "", 5)),\(rank("day", "all", "2024-02-30", 2))]")
        ])
        let board = try decode(json).leaderboard(for: .day, category: .all)
        XCTAssertTrue(board.isEmpty)
    }

    func testBadDateWorkExcludedDoesNotBreakPool() throws {
        // 坏日期记录仅被忽略不导致整池失败——work1 该组合全为坏日期 → 不入榜，
        // work2 有合法日期 → 正常入榜
        let json = response(works: [
            workJSON(id: 1, title: "Bad", rankArray: "[\(rank("day", "all", "not-a-date", 1)),\(rank("day", "all", "2024-02-30", 2))]")
            ,workJSON(id: 2, title: "Good", rankArray: "[\(rank("day", "all", "2024-01-10", 3))]")
        ])
        let board = try decode(json).leaderboard(for: .day, category: .all)
        XCTAssertEqual(board.map(\.work.id), [2])
        XCTAssertEqual(board[0].rank, 3)
    }

    func testSameValidDateTakesMinRank() throws {
        // 同一合法 rank_date 两条 rank=5 / rank=2 → 取 rank 最小（2）
        let json = response(works: [
            workJSON(id: 1, title: "W", rankArray: "[\(rank("day", "all", "2024-01-10", 5)),\(rank("day", "all", "2024-01-10", 2))]")
        ])
        let board = try decode(json).leaderboard(for: .day, category: .all)
        XCTAssertEqual(board[0].rank, 2)
        XCTAssertEqual(board[0].rankDate, "2024-01-10")
    }

    // MARK: - rank 数组单个 null/string 不让合法项全丢（逐元素 lossy decode）

    func testRankArrayWithNullElementKeepsValidOnes() throws {
        let arr = "[\(rank("day", "all", "2024-01-10", 1)),null,\(rank("day", "all", "2024-01-11", 2))]"
        let json = response(works: [workJSON(id: 1, title: "W", rankArray: arr)])
        let res = try decode(json)
        XCTAssertEqual(res.works[0].ranks.count, 2)
        let board = res.leaderboard(for: .day, category: .all)
        XCTAssertEqual(board.count, 1)
        XCTAssertEqual(board[0].rank, 2)
        XCTAssertEqual(board[0].rankDate, "2024-01-11")
    }

    func testRankArrayWithStringElementKeepsValidOnes() throws {
        let arr = "[\(rank("day", "all", "2024-01-10", 1)),\"bad-element\",\(rank("day", "all", "2024-01-11", 3))]"
        let json = response(works: [workJSON(id: 1, title: "W", rankArray: arr)])
        let res = try decode(json)
        XCTAssertEqual(res.works[0].ranks.count, 2)
        let board = res.leaderboard(for: .day, category: .all)
        XCTAssertEqual(board[0].rank, 3)
    }

    func testRankArrayAllNullsYieldsEmpty() throws {
        let json = response(works: [workJSON(id: 1, title: "W", rankArray: "[null,null,null]")])
        let res = try decode(json)
        XCTAssertTrue(res.works[0].ranks.isEmpty)
        XCTAssertTrue(res.leaderboard(for: .day, category: .all).isEmpty)
    }

    func testRankArrayMixedNullAndInvalidKeepsOnlyValid() throws {
        // 混入 null 和缺 term 的对象，验证逐元素解码及后续组合筛选各自的边界。
        let arr = "[null,\(rank("day", "all", "2024-01-10", 4)),{\"rank_date\":\"2024-01-11\",\"rank\":7},\(rank("day", "all", "2024-01-12", 1))]"
        let json = response(works: [workJSON(id: 1, title: "W", rankArray: arr)])
        let res = try decode(json)
        // null 跳过；缺 term 项解码成功（term=""）但不匹配 day/all；共保留 3 个 rank 记录
        XCTAssertEqual(res.works[0].ranks.count, 3)
        // 实际入榜的是 2 个 day/all 合法项中最新日期者
        let board = res.leaderboard(for: .day, category: .all)
        XCTAssertEqual(board.count, 1)
        XCTAssertEqual(board[0].rank, 1)
    }

    // MARK: - 请求体契约

    func testRequestBodyExcludesRankTermCategory() throws {
        let body = PopularRankingRequest()
        let data = try JSONEncoder().encode(body)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let keys = Set(json.keys)
        XCTAssertFalse(keys.contains("rank"), "请求体不得包含 rank")
        XCTAssertFalse(keys.contains("term"), "请求体不得包含 term")
        XCTAssertFalse(keys.contains("category"), "请求体不得包含 category")
        XCTAssertEqual(keys, ["keyword", "page", "pageSize", "subtitle", "localSubtitledWorks", "withPlaylistStatus"])
    }

    func testRequestBodyKeywordIsSingleSpace() throws {
        // 请求关键字保持生产约定的单空格。
        XCTAssertEqual(PopularRankingRequest().keyword, " ")
        XCTAssertNotEqual(PopularRankingRequest().keyword, "")
    }

    func testRequestBodyDefaultPageSizeIs100() throws {
        // 榜单池默认 pageSize=100
        let body = PopularRankingRequest()
        XCTAssertEqual(body.pageSize, 100)
        let data = try JSONEncoder().encode(body)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["pageSize"] as? Int, 100)
    }

    func testRequestBodyEncodesExpectedFields() throws {
        let body = PopularRankingRequest(keyword: " ", page: 2, pageSize: 50, subtitle: 1)
        let data = try JSONEncoder().encode(body)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["keyword"] as? String, " ")
        XCTAssertEqual(json["page"] as? Int, 2)
        XCTAssertEqual(json["pageSize"] as? Int, 50)
        XCTAssertEqual(json["subtitle"] as? Int, 1)
        XCTAssertEqual(json["localSubtitledWorks"] as? [String], [])
        XCTAssertEqual(json["withPlaylistStatus"] as? [String], [])
    }

    // MARK: - 严格 ISO 日期 round-trip（闰年/非闰年/滚动日期）

    func testLeapYearFeb29IsValid() throws {
        // 闰年 2/29 是合法日期 → 胜过非法日期，取闰年 2/29 的 rank
        let json = response(works: [
            workJSON(id: 1, title: "W", rankArray: "[\(rank("day", "all", "not-a-date", 1)),\(rank("day", "all", "2024-02-29", 5))]")
        ])
        let board = try decode(json).leaderboard(for: .day, category: .all)
        XCTAssertEqual(board.count, 1)
        XCTAssertEqual(board[0].rank, 5)
        XCTAssertEqual(board[0].rankDate, "2024-02-29")
    }

    func testNonLeapYearFeb29IsInvalid() throws {
        // 非闰年 2023-02-29 是非法日期 → 不胜过合法 2023-01-10
        let json = response(works: [
            workJSON(id: 1, title: "W", rankArray: "[\(rank("day", "all", "2023-02-29", 1)),\(rank("day", "all", "2023-01-10", 5))]")
        ])
        let board = try decode(json).leaderboard(for: .day, category: .all)
        XCTAssertEqual(board[0].rank, 5)
        XCTAssertEqual(board[0].rankDate, "2023-01-10")
    }

    func testFeb30IsInvalid() throws {
        // 2/30 任何年份都非法 → 不胜过合法日期
        let json = response(works: [
            workJSON(id: 1, title: "W", rankArray: "[\(rank("day", "all", "2024-02-30", 1)),\(rank("day", "all", "2024-01-10", 5))]")
        ])
        let board = try decode(json).leaderboard(for: .day, category: .all)
        XCTAssertEqual(board[0].rank, 5)
        XCTAssertEqual(board[0].rankDate, "2024-01-10")
    }

    func testApr31IsInvalid() throws {
        // 4/31 非法（4月只有30天）→ 不胜过合法日期
        let json = response(works: [
            workJSON(id: 1, title: "W", rankArray: "[\(rank("day", "all", "2024-04-31", 1)),\(rank("day", "all", "2024-04-10", 5))]")
        ])
        let board = try decode(json).leaderboard(for: .day, category: .all)
        XCTAssertEqual(board[0].rank, 5)
        XCTAssertEqual(board[0].rankDate, "2024-04-10")
    }
    // MARK: - 排名记录日期分组（保留全部 work 各自最新，不做全局日期过滤）

    func testLeaderboardKeepsAllWorksAcrossDatesSortedByDateDescThenRank() throws {
        // 三个 work 各自不同日期都 rank=1（三个历史快照的"第1名"）。
        // 全部保留，按 rank_date 降序，同日期内 rank 升序。
        let json = response(works: [
            workJSON(id: 1, title: "W1", rankArray: "[\(rank("day", "all", "2024-01-10", 1))]"),
            workJSON(id: 2, title: "W2", rankArray: "[\(rank("day", "all", "2024-01-15", 1))]"),
            workJSON(id: 3, title: "W3", rankArray: "[\(rank("day", "all", "2024-01-20", 1))]")
        ])
        let board = try decode(json).leaderboard(for: .day, category: .all)
        XCTAssertEqual(board.map(\.work.id), [3, 2, 1])
        XCTAssertEqual(board.map(\.rank), [1, 1, 1])
        XCTAssertEqual(board.map(\.rankDate), ["2024-01-20", "2024-01-15", "2024-01-10"])
    }

    func testLeaderboardSameDateTiedRankAllKeptAndOlderDateAlsoKept() throws {
        // 2024-01-20 两个 work 并列官方 rank=1 全部保留；旧日期 2024-01-10 rank=1 也保留。
        let json = response(works: [
            workJSON(id: 1, title: "Old", rankArray: "[\(rank("day", "all", "2024-01-10", 1))]"),
            workJSON(id: 2, title: "A", rankArray: "[\(rank("day", "all", "2024-01-20", 1))]"),
            workJSON(id: 3, title: "B", rankArray: "[\(rank("day", "all", "2024-01-20", 1))]")
        ])
        let board = try decode(json).leaderboard(for: .day, category: .all)
        XCTAssertEqual(board.map(\.work.id), [2, 3, 1])
        XCTAssertEqual(board.map(\.rank), [1, 1, 1])
        XCTAssertEqual(board.map(\.rankDate), ["2024-01-20", "2024-01-20", "2024-01-10"])
    }

    func testWorkOnlyOnOlderDateKeptWithOwnLatest() throws {
        // work1 自身最新 2024-01-15 rank=2（另有 2024-01-10 rank=5），work2 2024-01-20 rank=1。
        // work1 保留其自身最新 01-15 rank=2，不因全局最新是 01-20 而排除。
        let json = response(works: [
            workJSON(id: 1, title: "W1", rankArray: "[\(rank("day", "all", "2024-01-10", 5)),\(rank("day", "all", "2024-01-15", 2))]"),
            workJSON(id: 2, title: "W2", rankArray: "[\(rank("day", "all", "2024-01-20", 1))]")
        ])
        let board = try decode(json).leaderboard(for: .day, category: .all)
        XCTAssertEqual(board.map(\.work.id), [2, 1])
        XCTAssertEqual(board.map(\.rank), [1, 2])
        XCTAssertEqual(board.map(\.rankDate), ["2024-01-20", "2024-01-15"])
    }

    func testOfficialRankGap24Then28Preserved() throws {
        // 官方跳号 24→28→30 原样保留，不补号、不按下标重排。
        let json = response(works: [
            workJSON(id: 1, title: "W1", rankArray: "[\(rank("day", "all", "2024-01-10", 24))]"),
            workJSON(id: 2, title: "W2", rankArray: "[\(rank("day", "all", "2024-01-10", 28))]"),
            workJSON(id: 3, title: "W3", rankArray: "[\(rank("day", "all", "2024-01-10", 30))]")
        ])
        let board = try decode(json).leaderboard(for: .day, category: .all)
        XCTAssertEqual(board.map(\.work.id), [1, 2, 3])
        XCTAssertEqual(board.map(\.rank), [24, 28, 30])
    }

    func testSameWorkSameDateTakesMinRank() throws {
        // work1 在同日 2024-01-20 有两条记录 rank=5/rank=2 → 取 rank 最小（2）。
        let json = response(works: [
            workJSON(id: 1, title: "W1", rankArray: "[\(rank("day", "all", "2024-01-20", 5)),\(rank("day", "all", "2024-01-20", 2))]"),
            workJSON(id: 2, title: "W2", rankArray: "[\(rank("day", "all", "2024-01-20", 1))]")
        ])
        let board = try decode(json).leaderboard(for: .day, category: .all)
        XCTAssertEqual(board.map(\.work.id), [2, 1])
        XCTAssertEqual(board.map(\.rank), [1, 2])
    }

    func testInvalidDateRecordExcludedWorkWithoutValidDateDropped() throws {
        // 非法日期 2024-13-40 rank=1 不入榜（latestRank 预过滤合法 ISO 日期）。
        // work1 只有非法日期 → 无合法记录 → 不入榜；work2 合法 → 入榜。
        let json = response(works: [
            workJSON(id: 1, title: "Bad", rankArray: "[\(rank("day", "all", "2024-13-40", 1))]"),
            workJSON(id: 2, title: "Good", rankArray: "[\(rank("day", "all", "2024-01-10", 5))]")
        ])
        let board = try decode(json).leaderboard(for: .day, category: .all)
        XCTAssertEqual(board.map(\.work.id), [2])
        XCTAssertEqual(board[0].rank, 5)
        XCTAssertEqual(board[0].rankDate, "2024-01-10")
    }

    func testTermCategoryIsolation() throws {
        // 不同 term/category 的记录互不污染。
        let json = response(works: [
            workJSON(id: 1, title: "D", rankArray: "[\(rank("day", "all", "2024-01-20", 1))]"),
            workJSON(id: 2, title: "W", rankArray: "[\(rank("week", "all", "2024-01-07", 1))]")
        ])
        let res = try decode(json)
        XCTAssertEqual(res.leaderboard(for: .day, category: .all).map(\.work.id), [1])
        XCTAssertEqual(res.leaderboard(for: .week, category: .all).map(\.work.id), [2])
        XCTAssertTrue(res.leaderboard(for: .month, category: .all).isEmpty)
        XCTAssertTrue(res.leaderboard(for: .day, category: .voice).isEmpty)
    }

    func testDuplicateWorkIDMergesLatestRankIndependentlyOfInputOrder() throws {
        // 异常响应中同一 work.id 出现两次：较新日期必须覆盖较旧日期，不能由最后输入项决定。
        let older = workJSON(id: 7, title: "旧快照", rankArray: "[\(rank("day", "voice", "2024-01-10", 5))]")
        let newer = workJSON(id: 7, title: "新快照", rankArray: "[\(rank("day", "voice", "2024-01-20", 2))]")
        let oldThenNew = try decode(response(works: [older, newer]))
        let newThenOld = try decode(response(works: [newer, older]))

        let first = oldThenNew.leaderboard(for: .day, category: .voice)
        let second = newThenOld.leaderboard(for: .day, category: .voice)
        XCTAssertEqual(first.map(\.work.id), [7])
        XCTAssertEqual(second.map(\.work.id), [7])
        XCTAssertEqual(first.map(\.rankDate), ["2024-01-20"])
        XCTAssertEqual(second.map(\.rankDate), ["2024-01-20"])
        XCTAssertEqual(first.map(\.rank), [2])
        XCTAssertEqual(second.map(\.rank), [2])
        XCTAssertEqual(first[0].work.title, "新快照")
        XCTAssertEqual(second[0].work.title, "新快照")
        XCTAssertEqual(oldThenNew.latestRecordDate(for: .day, category: .voice), "2024-01-20")
        XCTAssertEqual(newThenOld.latestRecordDate(for: .day, category: .voice), "2024-01-20")
        XCTAssertEqual(oldThenNew.groupedLeaderboard(for: .day, category: .voice),
                       newThenOld.groupedLeaderboard(for: .day, category: .voice))
    }

    func testDuplicateWorkIDSameDateTakesLowerRankIndependentlyOfInputOrder() throws {
        // 同一 work.id、同一日期的重复项取更小 rank，rank 大小反转不改变结果。
        let higher = workJSON(id: 8, title: "高排名数值", rankArray: "[\(rank("day", "voice", "2024-01-20", 5))]")
        let lower = workJSON(id: 8, title: "低排名数值", rankArray: "[\(rank("day", "voice", "2024-01-20", 2))]")
        let highThenLow = try decode(response(works: [higher, lower]))
        let lowThenHigh = try decode(response(works: [lower, higher]))

        let first = highThenLow.leaderboard(for: .day, category: .voice)
        let second = lowThenHigh.leaderboard(for: .day, category: .voice)
        XCTAssertEqual(first.map(\.rank), [2])
        XCTAssertEqual(second.map(\.rank), [2])
        XCTAssertEqual(first.map(\.rankDate), ["2024-01-20"])
        XCTAssertEqual(second.map(\.rankDate), ["2024-01-20"])
        XCTAssertEqual(first.map(\.work.id), second.map(\.work.id))
        XCTAssertEqual(highThenLow.groupedLeaderboard(for: .day, category: .voice),
                       lowThenHigh.groupedLeaderboard(for: .day, category: .voice))
    }

    func testDuplicateWorkIDSameDateAndRankUsesStableWorkTieBreak() throws {
        // 日期和 rank 都相同，按稳定 Work key 选 title 较小者；结果不依赖输入顺序。
        let zulu = workJSON(id: 9, title: "Zulu", rankArray: "[\(rank("day", "voice", "2024-01-20", 2))]")
        let alpha = workJSON(id: 9, title: "Alpha", rankArray: "[\(rank("day", "voice", "2024-01-20", 2))]")
        let zuluThenAlpha = try decode(response(works: [zulu, alpha]))
        let alphaThenZulu = try decode(response(works: [alpha, zulu]))

        let first = zuluThenAlpha.leaderboard(for: .day, category: .voice)
        let second = alphaThenZulu.leaderboard(for: .day, category: .voice)
        XCTAssertEqual(first.count, 1)
        XCTAssertEqual(second.count, 1)
        XCTAssertEqual(first[0].work.title, "Alpha")
        XCTAssertEqual(second[0].work.title, "Alpha")
        XCTAssertEqual(zuluThenAlpha.groupedLeaderboard(for: .day, category: .voice),
                       alphaThenZulu.groupedLeaderboard(for: .day, category: .voice))
    }

    // MARK: - latestRecordDate 与 groupedLeaderboard

    func testLatestRecordDateIsMaxRankDate() throws {
        let json = response(works: [
            workJSON(id: 1, title: "W1", rankArray: "[\(rank("day", "all", "2024-01-10", 1))]"),
            workJSON(id: 2, title: "W2", rankArray: "[\(rank("day", "all", "2024-06-28", 20))]")
        ])
        let res = try decode(json)
        XCTAssertEqual(res.latestRecordDate(for: .day, category: .all), "2024-06-28")
    }

    func testLatestRecordDateNilWhenEmpty() throws {
        let json = response(works: [])
        XCTAssertNil(try decode(json).latestRecordDate(for: .day, category: .all))
    }

    func testLatestRecordDateNilWhenNoMatchingTermCategory() throws {
        let json = response(works: [
            workJSON(id: 1, title: "W1", rankArray: "[\(rank("day", "all", "2024-01-10", 1))]")
        ])
        XCTAssertNil(try decode(json).latestRecordDate(for: .month, category: .voice))
    }

    func testGroupedLeaderboardSplitsByDateDescending() throws {
        let json = response(works: [
            workJSON(id: 1, title: "W1", rankArray: "[\(rank("day", "all", "2024-01-10", 1))]"),
            workJSON(id: 2, title: "W2", rankArray: "[\(rank("day", "all", "2024-01-20", 5))]"),
            workJSON(id: 3, title: "W3", rankArray: "[\(rank("day", "all", "2024-01-20", 2))]")
        ])
        let groups = try decode(json).groupedLeaderboard(for: .day, category: .all)
        XCTAssertEqual(groups.count, 2)
        XCTAssertEqual(groups[0].rankDate, "2024-01-20")
        XCTAssertEqual(groups[0].entries.map(\.work.id), [3, 2])
        XCTAssertEqual(groups[0].entries.map(\.rank), [2, 5])
        XCTAssertEqual(groups[1].rankDate, "2024-01-10")
        XCTAssertEqual(groups[1].entries.map(\.work.id), [1])
    }

    func testGroupedLeaderboardWithinGroupSameRankWorkIdAscending() throws {
        // 同日同 rank 并列 → work.id 升序稳定。
        let json = response(works: [
            workJSON(id: 5, title: "W5", rankArray: "[\(rank("day", "all", "2024-01-10", 1))]"),
            workJSON(id: 3, title: "W3", rankArray: "[\(rank("day", "all", "2024-01-10", 1))]"),
            workJSON(id: 4, title: "W4", rankArray: "[\(rank("day", "all", "2024-01-10", 1))]")
        ])
        let groups = try decode(json).groupedLeaderboard(for: .day, category: .all)
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups[0].entries.map(\.work.id), [3, 4, 5])
    }

    func testGroupedLeaderboardDifferentDatesSameRankAllKept() throws {
        // 不同日期重复官方 rank 全部保留（不按 rank 去重）。
        let json = response(works: [
            workJSON(id: 1, title: "W1", rankArray: "[\(rank("day", "all", "2024-01-10", 1))]"),
            workJSON(id: 2, title: "W2", rankArray: "[\(rank("day", "all", "2024-01-20", 1))]")
        ])
        let groups = try decode(json).groupedLeaderboard(for: .day, category: .all)
        XCTAssertEqual(groups.count, 2)
        XCTAssertEqual(groups[0].rankDate, "2024-01-20")
        XCTAssertEqual(groups[0].entries[0].rank, 1)
        XCTAssertEqual(groups[1].rankDate, "2024-01-10")
        XCTAssertEqual(groups[1].entries[0].rank, 1)
    }

    func testGroupedLeaderboardEmptyWhenNoMatch() throws {
        let json = response(works: [
            workJSON(id: 1, title: "W1", rankArray: "[\(rank("day", "all", "2024-01-10", 1))]")
        ])
        XCTAssertTrue(try decode(json).groupedLeaderboard(for: .month, category: .voice).isEmpty)
    }

    // MARK: - 生产分布回归（81 作品、45 不同 rank_date、全局最大日期仅 rank20）

    func testProductionDistributionRegressionKeepsAllWorksAcrossManyDates() throws {
        // 81 件作品分布在 45 个日期，最新日期仅有一项；仍应保留所有作品并按日期分组。
        var dates: [String] = []
        for d in 15...31 { dates.append(String(format: "2026-05-%02d", d)) }
        for d in 1...28 { dates.append(String(format: "2026-06-%02d", d)) }
        XCTAssertEqual(dates.count, 45)
        XCTAssertEqual(dates.last, "2026-06-28")
        var worksJSON: [String] = []
        worksJSON.append(workJSON(id: 1, title: "W1", rankArray: "[\(rank("day", "voice", dates[44], 20))]"))
        // work2..81：80 个 work 分布在其余 44 个日期（循环），每 work 取其日期的确定性 rank。
        for w in 2...81 {
            let dateIndex = (w - 2) % 44
            let r = ((w - 1) % 30) + 1
            worksJSON.append(workJSON(id: w, title: "W\(w)", rankArray: "[\(rank("day", "voice", dates[dateIndex], r))]"))
        }
        let json = response(works: worksJSON)
        let res = try decode(json)
        let board = res.leaderboard(for: .day, category: .voice)
        XCTAssertEqual(board.count, 81)
        XCTAssertEqual(res.latestRecordDate(for: .day, category: .voice), "2026-06-28")
        let groups = res.groupedLeaderboard(for: .day, category: .voice)
        XCTAssertEqual(groups.count, 45)
        XCTAssertEqual(groups[0].rankDate, "2026-06-28")
        XCTAssertEqual(groups[0].entries.count, 1)
        XCTAssertEqual(groups[0].entries[0].rank, 20)
    }
}
