import XCTest
@testable import Neiro

/// 官方音声榜状态机、缓存与取消测试。
/// 覆盖空池 TTL、刷新保旧、筛选空态、本地周期切换、时钟回拨及缓存命中保留非阻断错误。
/// 直接或包装的取消均恢复请求前稳定态；门闩验证迟到响应与错误不能覆盖新请求。
/// 同时检查固定 voice 分类、公开接口错误文案、来源标注与按日期分组。
@MainActor
final class RankingServiceTests: XCTestCase {

    // MARK: - JSON 夹具

    private func rank(_ term: String, _ category: String, _ date: String, _ pos: Int) -> String {
        "{\"term\":\"\(term)\",\"category\":\"\(category)\",\"rank_date\":\"\(date)\",\"rank\":\(pos)}"
    }

    private func workJSON(id: Int, title: String, ranks: String) -> String {
        "{\"id\":\(id),\"title\":\"\(title)\",\"rank\":\(ranks)}"
    }

    private func makeResponse(works: [(id: Int, title: String, ranks: String)]) throws -> PopularRankingResponse {
        let worksJSON = works.map { workJSON(id: $0.id, title: $0.title, ranks: $0.ranks) }
            .joined(separator: ",")
        let json = "{\"works\":[\(worksJSON)],\"pagination\":{\"currentPage\":1,\"pageSize\":100,\"totalCount\":\(works.count)}}"
        return try JSONDecoder().decode(PopularRankingResponse.self, from: Data(json.utf8))
    }

    private func emptyResponse() -> PopularRankingResponse {
        PopularRankingResponse(works: [], pagination: Pagination(currentPage: 1, pageSize: 100, totalCount: 0))
    }

    private func transportError() -> Error {
        AsmrAPIError.transport(URLError(.notConnectedToInternet))
    }

    /// 构造直接及 API 包装的取消错误。
    private func urlCancelledError() -> Error { URLError(.cancelled) }
    private func transportCancellationError() -> Error { AsmrAPIError.transport(CancellationError()) }
    private func transportURLCancelledError() -> Error { AsmrAPIError.transport(URLError(.cancelled)) }

    // MARK: - Mock

    /// 递进时钟：每次 advance 推进时间（用于跨 await 控制过期）。
    private final class TestClock {
        var current: Date
        init(_ date: Date) { self.current = date }
        func advance(by seconds: TimeInterval) { current = current.addingTimeInterval(seconds) }
    }

    /// 按调用顺序消费 Result 队列，允许确定性安排成功与失败；耗尽后返回空池。
    @MainActor
    private final class MockFetcher {
        private(set) var callCount = 0
        var steps: [Result<PopularRankingResponse, Error>] = []
        func fetch(page: Int, pageSize: Int, subtitle: Int) async throws -> PopularRankingResponse {
            let idx = callCount
            callCount += 1
            if idx < steps.count {
                return try steps[idx].get()
            }
            return PopularRankingResponse(works: [], pagination: Pagination(currentPage: 1, pageSize: 100, totalCount: 0))
        }
    }

    /// 挂起每次 fetch，由测试指定返回顺序；按累计调用次数同步，避免请求先到造成丢唤醒。
    /// 等待超时会结束全部 fetch 与 waiter；正常唤醒取消超时任务，release 拒绝重复恢复。
    /// isDrained 用于检查测试没有遗留挂起任务。
    @MainActor
    private final class GatedFetcher {
        private(set) var callCount = 0
        private var continuations: [CheckedContinuation<PopularRankingResponse, Error>?] = []
        private var countWaiters: [(atLeast: Int, box: WaiterBox)] = []

        enum Step { case success(PopularRankingResponse); case failure(Error) }
        enum WaitError: Error { case timeout }

        func fetch(page: Int, pageSize: Int, subtitle: Int) async throws -> PopularRankingResponse {
            callCount += 1
            let satisfied = countWaiters.filter { callCount >= $0.atLeast && !$0.box.resumed }
            for w in satisfied {
                w.box.resumed = true
                w.box.timeoutTask?.cancel()
                w.box.cont.resume()
            }
            countWaiters.removeAll { $0.box.resumed }
            return try await withCheckedThrowingContinuation { cont in
                continuations.append(cont)
            }
        }

        /// 等到累计调用数达标；超时抛错并恢复全部挂起者，避免 async let 或 waiter 永久挂起。
        func waitUntilCallCount(atLeast n: Int, timeoutSeconds: TimeInterval = 5) async throws {
            if callCount >= n { return }
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) -> Void in
                let box = WaiterBox(cont: cont)
                countWaiters.append((atLeast: n, box: box))
                box.timeoutTask = Task { @MainActor [weak self] in
                    do {
                        try await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                    } catch {
                        // 被 fetch 成功唤醒后 cancel，直接退出不动作。
                        return
                    }
                    guard let self else { return }
                    guard !box.resumed else { return }
                    // 超时：abort 所有挂起 fetch continuations，避免 async let 永久挂起。
                    for i in 0..<self.continuations.count {
                        if let c = self.continuations[i] {
                            self.continuations[i] = nil
                            c.resume(throwing: WaitError.timeout)
                        }
                    }
                    // 超时必须唤醒全部 waiter，而不只当前等待者。
                    let pending = self.countWaiters.filter { !$0.box.resumed }
                    for w in pending {
                        w.box.resumed = true
                        w.box.timeoutTask?.cancel()
                        w.box.cont.resume(throwing: WaitError.timeout)
                    }
                    self.countWaiters.removeAll()
                }
            }
        }

        /// 释放第 idx（0-based）次挂起的调用，按 step 返回或抛错。防重复 resume。
        /// 正常路径断言索引存在且未 resume（XCTFail 揭露测试错误）；超时路径已 abort 全部不会到达。
        func release(_ idx: Int, _ step: Step) {
            guard idx < continuations.count else {
                XCTFail("release idx \(idx) 越界（continuations.count=\(continuations.count)）")
                return
            }
            guard let cont = continuations[idx] else {
                XCTFail("release idx \(idx) 已 resume")
                return
            }
            continuations[idx] = nil
            switch step {
            case .success(let r): cont.resume(returning: r)
            case .failure(let e): cont.resume(throwing: e)
            }
        }

        /// 测试结束断言无 pending fetch/waiter（正常路径全部 release 或超时 abort 后均应为空）。
        var isDrained: Bool {
            continuations.allSatisfy { $0 == nil } && countWaiters.isEmpty
        }
    }

    /// countWaiters 的可变 resume 标志 + timeout Task 包装。
    /// 仅 @MainActor 访问；`@unchecked Sendable` 以便在 `@Sendable` continuation body 中捕获。
    private final class WaiterBox: @unchecked Sendable {
        var resumed: Bool = false
        let cont: CheckedContinuation<Void, Error>
        var timeoutTask: Task<Void, Never>?
        init(cont: CheckedContinuation<Void, Error>) { self.cont = cont }
    }

    private func makeService(clock: TestClock, fetcher: MockFetcher) -> RankingService {
        RankingService(api: AsmrAPI(), now: { clock.current }, fetchRanking: { p, ps, s in
            try await fetcher.fetch(page: p, pageSize: ps, subtitle: s)
        })
    }

    // MARK: - 初始状态

    func testInitialState_idle() {
        let svc = RankingService(api: AsmrAPI())
        XCTAssertEqual(svc.state, .idle)
        XCTAssertNil(svc.pool)
        XCTAssertFalse(svc.hasCachedResponse)
        XCTAssertFalse(svc.hasNonEmptyValidPool)
        XCTAssertTrue(svc.leaderboard.isEmpty)
        XCTAssertFalse(svc.isFilteredEmpty)
        XCTAssertNil(svc.refreshError)
        // 生产固定音声榜，默认 term=day、category=voice
        XCTAssertEqual(svc.selectedTerm, .day)
        XCTAssertEqual(svc.selectedCategory, .voice)
    }

    // MARK: - 状态机：无缓存首次加载

    func testLoadFirstNonEmptyResponseLoaded() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: 1_700_000_000))
        let fetcher = MockFetcher()
        fetcher.steps = [.success(try makeResponse(works: [
            (1, "W1", "[\(rank("day", "voice", "2024-01-10", 1))]"),
            (2, "W2", "[\(rank("day", "voice", "2024-01-10", 2))]")
        ]))]
        let svc = makeService(clock: clock, fetcher: fetcher)
        await svc.loadFirst()
        XCTAssertEqual(svc.state, .loaded)
        XCTAssertEqual(fetcher.callCount, 1)
        XCTAssertTrue(svc.hasCachedResponse)
        XCTAssertTrue(svc.hasNonEmptyValidPool)
        XCTAssertNotNil(svc.fetchedAt)
        XCTAssertNil(svc.refreshError)
        XCTAssertEqual(svc.leaderboard.map(\.work.id), [1, 2])
        XCTAssertEqual(svc.leaderboard.map(\.rank), [1, 2])
    }

    func testLoadFirstEmptyResponseNoCacheEmpty() async {
        let clock = TestClock(Date(timeIntervalSince1970: 1_700_000_000))
        let fetcher = MockFetcher()
        fetcher.steps = [.success(emptyResponse())]
        let svc = makeService(clock: clock, fetcher: fetcher)
        await svc.loadFirst()
        XCTAssertEqual(svc.state, .empty)
        XCTAssertEqual(fetcher.callCount, 1)
        // 成功空池也须缓存响应及时间，避免未过期时重复请求。
        XCTAssertTrue(svc.hasCachedResponse)
        XCTAssertFalse(svc.hasNonEmptyValidPool)
        XCTAssertNotNil(svc.fetchedAt)
        XCTAssertTrue(svc.leaderboard.isEmpty)
        XCTAssertFalse(svc.isFilteredEmpty)
    }

    func testLoadFirstErrorNoCacheError() async {
        let clock = TestClock(Date(timeIntervalSince1970: 1_700_000_000))
        let fetcher = MockFetcher()
        fetcher.steps = [.failure(transportError())]
        let svc = makeService(clock: clock, fetcher: fetcher)
        await svc.loadFirst()
        if case .error = svc.state {
        } else {
            XCTFail("预期 .error，实际 \(svc.state)")
        }
        XCTAssertNil(svc.pool)
        XCTAssertFalse(svc.hasCachedResponse)
        XCTAssertFalse(svc.hasNonEmptyValidPool)
    }

    // MARK: - 缓存命中：未过期不重新请求

    func testLoadFirstCachedNotExpiredNoRequest() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: 1_700_000_000))
        let fetcher = MockFetcher()
        fetcher.steps = [.success(try makeResponse(works: [
            (1, "W1", "[\(rank("day", "voice", "2024-01-10", 1))]")
        ]))]
        let svc = makeService(clock: clock, fetcher: fetcher)
        await svc.loadFirst()
        XCTAssertEqual(fetcher.callCount, 1)
        // 再次 loadFirst：缓存未过期，不发请求
        await svc.loadFirst()
        XCTAssertEqual(fetcher.callCount, 1)
        XCTAssertEqual(svc.state, .loaded)
        XCTAssertNil(svc.refreshError)
    }

    // MARK: - 空池缓存遵守 TTL

    func testEmptyPoolCacheObservesTTLNoReRequest() async {
        let clock = TestClock(Date(timeIntervalSince1970: 1_700_000_000))
        let fetcher = MockFetcher()
        fetcher.steps = [.success(emptyResponse())]
        let svc = makeService(clock: clock, fetcher: fetcher)
        await svc.loadFirst()
        XCTAssertEqual(svc.state, .empty)
        XCTAssertEqual(fetcher.callCount, 1)
        XCTAssertTrue(svc.hasCachedResponse)
        XCTAssertFalse(svc.hasNonEmptyValidPool)

        // 未过期再次 loadFirst：空缓存也不重复请求，保持 empty
        clock.advance(by: 599)
        XCTAssertFalse(svc.isCacheExpired)
        await svc.loadFirst()
        XCTAssertEqual(fetcher.callCount, 1)
        XCTAssertEqual(svc.state, .empty)
    }

    func testEmptyPoolCacheExpiredTriggersRefresh() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: 1_700_000_000))
        let fetcher = MockFetcher()
        fetcher.steps = [
            .success(emptyResponse()),
            .success(try makeResponse(works: [(1, "W1", "[\(rank("day", "voice", "2024-01-10", 1))]")]))
        ]
        let svc = makeService(clock: clock, fetcher: fetcher)
        await svc.loadFirst()
        XCTAssertEqual(svc.state, .empty)
        XCTAssertEqual(fetcher.callCount, 1)

        // 过期后：空缓存过期也触发请求
        clock.advance(by: RankingService.cacheTTLSeconds + 1)
        XCTAssertTrue(svc.isCacheExpired)
        await svc.loadFirst()
        XCTAssertEqual(fetcher.callCount, 2)
        XCTAssertEqual(svc.state, .loaded)
        XCTAssertEqual(svc.leaderboard.map(\.work.id), [1])
    }

    // MARK: - 空/错误不覆盖非空有效池

    func testRefreshEmptyDoesNotOverwriteNonEmptyPool() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: 1_700_000_000))
        let fetcher = MockFetcher()
        fetcher.steps = [
            .success(try makeResponse(works: [(1, "W1", "[\(rank("day", "voice", "2024-01-10", 1))]")])),
            .success(emptyResponse())  // 刷新返回空池
        ]
        let svc = makeService(clock: clock, fetcher: fetcher)
        await svc.loadFirst()
        XCTAssertEqual(svc.state, .loaded)
        let originalWorkIds = svc.leaderboard.map(\.work.id)
        XCTAssertEqual(originalWorkIds, [1])

        // 强制刷新返回空池：不应覆盖非空有效池
        await svc.refresh()
        XCTAssertEqual(fetcher.callCount, 2)
        XCTAssertEqual(svc.state, .loaded)
        XCTAssertNotNil(svc.refreshError)
        XCTAssertEqual(svc.leaderboard.map(\.work.id), originalWorkIds)
    }

    func testRefreshErrorDoesNotOverwriteNonEmptyPool() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: 1_700_000_000))
        let fetcher = MockFetcher()
        // 首次成功后刷新失败，验证旧内容仍保留。
        fetcher.steps = [
            .success(try makeResponse(works: [
                (1, "W1", "[\(rank("day", "voice", "2024-01-10", 1))]"),
                (2, "W2", "[\(rank("day", "voice", "2024-01-10", 2))]")
            ])),
            .failure(transportError())  // 第二次调用（刷新）失败
        ]
        let svc = makeService(clock: clock, fetcher: fetcher)
        await svc.loadFirst()
        XCTAssertEqual(svc.state, .loaded)
        XCTAssertTrue(svc.hasNonEmptyValidPool)
        let originalIds = svc.leaderboard.map(\.work.id)
        XCTAssertEqual(originalIds, [1, 2])

        // 强制刷新失败：保留旧内容 + 非阻断错误，不切全屏错误
        await svc.refresh()
        XCTAssertEqual(fetcher.callCount, 2)
        XCTAssertEqual(svc.state, .loaded)
        XCTAssertNotNil(svc.refreshError)
        XCTAssertEqual(svc.leaderboard.map(\.work.id), originalIds)
        XCTAssertFalse(svc.showsFullScreenError)
    }

    // MARK: - 筛选空态

    func testIsFilteredEmptyWhenPoolNonEmptyButNoMatch() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: 1_700_000_000))
        let fetcher = MockFetcher()
        fetcher.steps = [.success(try makeResponse(works: [
            (1, "W1", "[\(rank("day", "voice", "2024-01-10", 1))]")  // 只有 day/voice
        ]))]
        let svc = makeService(clock: clock, fetcher: fetcher)
        await svc.loadFirst()
        XCTAssertEqual(svc.state, .loaded)
        XCTAssertFalse(svc.isFilteredEmpty)

        // 切 week：整池非空但 week 无匹配 → 筛选空态
        svc.selectTerm(.week)
        XCTAssertTrue(svc.isFilteredEmpty)
        XCTAssertFalse(svc.showsEmptyBoard)
        XCTAssertFalse(svc.showsFullScreenError)

        // 切回 day：恢复正常
        svc.selectTerm(.day)
        XCTAssertFalse(svc.isFilteredEmpty)
        XCTAssertEqual(svc.leaderboard.map(\.work.id), [1])
    }

    func testIsFilteredEmptyFalseWhenPoolEmpty() async {
        // 整池空时 isFilteredEmpty=false（那是 empty 态，非筛选空态）
        let clock = TestClock(Date(timeIntervalSince1970: 1_700_000_000))
        let fetcher = MockFetcher()
        fetcher.steps = [.success(emptyResponse())]
        let svc = makeService(clock: clock, fetcher: fetcher)
        await svc.loadFirst()
        XCTAssertEqual(svc.state, .empty)
        XCTAssertFalse(svc.isFilteredEmpty)
    }

    // MARK: - 日周月本地筛选（不重新请求）

    func testTermSwitchNoRequestAndLeaderboardChanges() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: 1_700_000_000))
        let fetcher = MockFetcher()
        // 两个 work：W1 day=1/week=2，W2 day=2/week=1
        fetcher.steps = [.success(try makeResponse(works: [
            (1, "W1", "[\(rank("day", "voice", "2024-01-10", 1)),\(rank("week", "voice", "2024-01-07", 2))]"),
            (2, "W2", "[\(rank("day", "voice", "2024-01-10", 2)),\(rank("week", "voice", "2024-01-07", 1))]")
        ]))]
        let svc = makeService(clock: clock, fetcher: fetcher)
        await svc.loadFirst()
        XCTAssertEqual(fetcher.callCount, 1)

        // 日榜：W1(1) 在前
        svc.selectTerm(.day)
        XCTAssertEqual(fetcher.callCount, 1)
        XCTAssertEqual(svc.leaderboard.map(\.work.id), [1, 2])
        XCTAssertEqual(svc.leaderboard.map(\.rank), [1, 2])

        // 切周榜：W2(1) 在前，不发请求
        svc.selectTerm(.week)
        XCTAssertEqual(fetcher.callCount, 1)
        XCTAssertEqual(svc.leaderboard.map(\.work.id), [2, 1])
        XCTAssertEqual(svc.leaderboard.map(\.rank), [1, 2])

        // 切月榜：无 month rank → 筛选空态（不发请求）
        svc.selectTerm(.month)
        XCTAssertEqual(fetcher.callCount, 1)
        XCTAssertTrue(svc.leaderboard.isEmpty)
        XCTAssertTrue(svc.isFilteredEmpty)
    }

    /// 生产固定音声榜，`selectedCategory` 为只读计算属性恒 `.voice`，无 `selectCategory` 可变入口，
    /// `leaderboard` 始终按 voice 筛选，任何操作（load/refresh/reset/selectTerm）都不漂回 `.all`。
    /// W1 有 day/voice=2 与 day/all=1；若 category 漂回 .all，leaderboard 会变为 [W1(1)]；
    /// 固定 voice 应始终 [W2(1), W1(2)]。
    func testCategoryFixedVoiceNeverDriftsToAll() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: 1_700_000_000))
        let fetcher = MockFetcher()
        let ranks = "[\(rank("day", "voice", "2024-01-10", 2)),\(rank("day", "all", "2024-01-10", 1))]"
        fetcher.steps = [
            .success(try makeResponse(works: [
                (1, "W1", ranks),
                (2, "W2", "[\(rank("day", "voice", "2024-01-10", 1))]")
            ])),
            .success(try makeResponse(works: [
                (1, "W1", ranks),
                (2, "W2", "[\(rank("day", "voice", "2024-01-10", 1))]")
            ]))
        ]
        let svc = makeService(clock: clock, fetcher: fetcher)

        // 默认 voice：W2(1)/W1(2)，不是 all 的 [W1(1)]
        XCTAssertEqual(svc.selectedCategory, .voice)
        await svc.loadFirst()
        XCTAssertEqual(fetcher.callCount, 1)
        XCTAssertEqual(svc.selectedCategory, .voice)
        XCTAssertEqual(svc.leaderboard.map(\.work.id), [2, 1])
        XCTAssertFalse(svc.leaderboard.map(\.work.id) == [1], "category 漂回 all")

        // 切周期再切回：category 仍 voice，leaderboard 仍 voice 筛选，不发请求
        svc.selectTerm(.week)
        XCTAssertEqual(svc.selectedCategory, .voice)
        XCTAssertEqual(fetcher.callCount, 1)
        svc.selectTerm(.day)
        XCTAssertEqual(svc.selectedCategory, .voice)
        XCTAssertEqual(svc.leaderboard.map(\.work.id), [2, 1])

        // 强刷：category 仍 voice，leaderboard 仍 voice 筛选
        await svc.refresh()
        XCTAssertEqual(svc.selectedCategory, .voice)
        XCTAssertEqual(svc.leaderboard.map(\.work.id), [2, 1])
        XCTAssertFalse(svc.leaderboard.map(\.work.id) == [1], "category 漂回 all")

        // reset：category 仍 voice
        svc.reset()
        XCTAssertEqual(svc.selectedCategory, .voice)
    }

    // MARK: - 文案

    func testVoiceCategoryLabelIs音声() {
        XCTAssertEqual(RankingService.Category.voice.label, "音声")
        XCTAssertEqual(RankingService.Category.all.label, "全部")
    }

    // MARK: - TTL 可注入时钟

    func testTTLNotExpiredNoRequest() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: 1_700_000_000))
        let fetcher = MockFetcher()
        fetcher.steps = [.success(try makeResponse(works: [
            (1, "W1", "[\(rank("day", "voice", "2024-01-10", 1))]")
        ]))]
        let svc = makeService(clock: clock, fetcher: fetcher)
        await svc.loadFirst()
        XCTAssertEqual(fetcher.callCount, 1)

        // 推进时间但未到 TTL（10 分钟 = 600 秒）
        clock.advance(by: 599)
        XCTAssertFalse(svc.isCacheExpired)
        await svc.loadFirst()
        XCTAssertEqual(fetcher.callCount, 1)
    }

    func testTTLExpiredTriggersRefresh() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: 1_700_000_000))
        let fetcher = MockFetcher()
        fetcher.steps = [
            .success(try makeResponse(works: [(1, "W1", "[\(rank("day", "voice", "2024-01-10", 1))]")])),
            .success(try makeResponse(works: [(2, "W2", "[\(rank("day", "voice", "2024-01-10", 1))]")]))
        ]
        let svc = makeService(clock: clock, fetcher: fetcher)
        await svc.loadFirst()
        XCTAssertEqual(fetcher.callCount, 1)
        XCTAssertEqual(svc.leaderboard.map(\.work.id), [1])

        // 推进时间超过 TTL
        clock.advance(by: RankingService.cacheTTLSeconds + 1)
        XCTAssertTrue(svc.isCacheExpired)
        await svc.loadFirst()
        XCTAssertEqual(fetcher.callCount, 2)
        XCTAssertEqual(svc.leaderboard.map(\.work.id), [2])
        XCTAssertEqual(svc.state, .loaded)
        XCTAssertNil(svc.refreshError)
    }

    func testForceRefreshOverridesTTL() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: 1_700_000_000))
        let fetcher = MockFetcher()
        fetcher.steps = [
            .success(try makeResponse(works: [(1, "W1", "[\(rank("day", "voice", "2024-01-10", 1))]")])),
            .success(try makeResponse(works: [(2, "W2", "[\(rank("day", "voice", "2024-01-10", 1))]")]))
        ]
        let svc = makeService(clock: clock, fetcher: fetcher)
        await svc.loadFirst()
        XCTAssertEqual(fetcher.callCount, 1)

        XCTAssertFalse(svc.isCacheExpired)
        await svc.loadFirst(forceRefresh: true)
        XCTAssertEqual(fetcher.callCount, 2)
        XCTAssertEqual(svc.leaderboard.map(\.work.id), [2])
    }

    /// 时钟回拨（now < fetchedAt，age < 0）视为过期——不把"未来"缓存当新鲜。
    func testClockRollbackTreatsFutureCacheAsExpired() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: 1_700_000_000))
        let fetcher = MockFetcher()
        fetcher.steps = [.success(try makeResponse(works: [
            (1, "W1", "[\(rank("day", "voice", "2024-01-10", 1))]")
        ]))]
        let svc = makeService(clock: clock, fetcher: fetcher)
        await svc.loadFirst()
        XCTAssertFalse(svc.isCacheExpired)

        // 时钟回拨：now 落到 fetchedAt 之前，age < 0 → 视为过期触发重新拉取
        clock.advance(by: -60)
        XCTAssertTrue(svc.isCacheExpired)
        await svc.loadFirst()
        XCTAssertEqual(fetcher.callCount, 2)
    }

    /// age == TTL 边界仍过期（`>=` 语义，非 `>`）。
    func testCacheAgeExactlyAtTTLIsExpired() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: 1_700_000_000))
        let fetcher = MockFetcher()
        fetcher.steps = [.success(try makeResponse(works: [
            (1, "W1", "[\(rank("day", "voice", "2024-01-10", 1))]")
        ]))]
        let svc = makeService(clock: clock, fetcher: fetcher)
        await svc.loadFirst()

        // 推进正好 TTL：age == TTL → 过期
        clock.advance(by: RankingService.cacheTTLSeconds)
        XCTAssertTrue(svc.isCacheExpired)
    }

    // MARK: - 刷新失败保留内容 + 非阻断错误

    func testRefreshFailureRetainsContentAndNonBlockingError() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: 1_700_000_000))
        let fetcher = MockFetcher()
        // 安排首次成功、第二次失败，覆盖带缓存的刷新错误。
        fetcher.steps = [
            .success(try makeResponse(works: [
                (1, "W1", "[\(rank("day", "voice", "2024-01-10", 1))]"),
                (2, "W2", "[\(rank("day", "voice", "2024-01-10", 2))]")
            ])),
            .failure(transportError())
        ]
        let svc = makeService(clock: clock, fetcher: fetcher)
        await svc.loadFirst()
        let originalIds = svc.leaderboard.map(\.work.id)
        XCTAssertEqual(originalIds, [1, 2])

        await svc.refresh()
        XCTAssertEqual(svc.leaderboard.map(\.work.id), originalIds)
        XCTAssertNotNil(svc.refreshError)
        XCTAssertFalse(svc.showsFullScreenError)
        XCTAssertTrue(svc.hasNonEmptyValidPool)
    }

    // MARK: - 取消不污染状态（四形态 + 空池缓存恢复）

    /// 形态1：直接 CancellationError，无缓存 → idle。
    func testCancellationDirectCancellationErrorNoCache() async {
        let clock = TestClock(Date(timeIntervalSince1970: 1_700_000_000))
        let fetcher = MockFetcher()
        fetcher.steps = [.failure(CancellationError())]
        let svc = makeService(clock: clock, fetcher: fetcher)
        await svc.loadFirst()
        XCTAssertEqual(svc.state, .idle)
        XCTAssertNil(svc.refreshError)
        XCTAssertNil(svc.pool)
        XCTAssertFalse(svc.showsFullScreenError)
    }

    /// 形态2：URLError.cancelled 直接抛出，无缓存 → idle。
    func testCancellationURLErrorCancelledNoCache() async {
        let clock = TestClock(Date(timeIntervalSince1970: 1_700_000_000))
        let fetcher = MockFetcher()
        fetcher.steps = [.failure(urlCancelledError())]
        let svc = makeService(clock: clock, fetcher: fetcher)
        await svc.loadFirst()
        XCTAssertEqual(svc.state, .idle)
        XCTAssertNil(svc.refreshError)
        XCTAssertNil(svc.pool)
        XCTAssertFalse(svc.showsFullScreenError)
    }

    /// 形态3：APIClient 包成 AsmrAPIError.transport(CancellationError)，有非空池 → loaded。
    func testCancellationTransportWrappedCancellationErrorWithPool() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: 1_700_000_000))
        let fetcher = MockFetcher()
        fetcher.steps = [
            .success(try makeResponse(works: [(1, "W1", "[\(rank("day", "voice", "2024-01-10", 1))]")])),
            .failure(transportCancellationError())
        ]
        let svc = makeService(clock: clock, fetcher: fetcher)
        await svc.loadFirst()
        XCTAssertEqual(svc.state, .loaded)
        let ids = svc.leaderboard.map(\.work.id)
        await svc.refresh()
        XCTAssertEqual(svc.state, .loaded)
        XCTAssertEqual(svc.leaderboard.map(\.work.id), ids)
        XCTAssertNil(svc.refreshError)
        XCTAssertFalse(svc.showsFullScreenError)
    }

    /// 形态4：APIClient 包成 AsmrAPIError.transport(URLError.cancelled)，有非空池 → loaded。
    func testCancellationTransportWrappedURLErrorCancelledWithPool() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: 1_700_000_000))
        let fetcher = MockFetcher()
        fetcher.steps = [
            .success(try makeResponse(works: [(1, "W1", "[\(rank("day", "voice", "2024-01-10", 1))]")])),
            .failure(transportURLCancelledError())
        ]
        let svc = makeService(clock: clock, fetcher: fetcher)
        await svc.loadFirst()
        XCTAssertEqual(svc.state, .loaded)
        let ids = svc.leaderboard.map(\.work.id)
        await svc.refresh()
        XCTAssertEqual(svc.state, .loaded)
        XCTAssertEqual(svc.leaderboard.map(\.work.id), ids)
        XCTAssertNil(svc.refreshError)
        XCTAssertFalse(svc.showsFullScreenError)
    }

    /// 空池缓存强制刷新被取消 → 恢复 .empty（不是 .idle），保留空池缓存与 fetchedAt。
    func testCancellationEmptyPoolCacheForcedRefreshRestoresEmpty() async {
        let clock = TestClock(Date(timeIntervalSince1970: 1_700_000_000))
        let fetcher = MockFetcher()
        fetcher.steps = [
            .success(emptyResponse()),
            .failure(CancellationError())  // 强制刷新被取消
        ]
        let svc = makeService(clock: clock, fetcher: fetcher)
        await svc.loadFirst()
        XCTAssertEqual(svc.state, .empty)
        XCTAssertTrue(svc.hasCachedResponse)
        XCTAssertFalse(svc.hasNonEmptyValidPool)
        XCTAssertNotNil(svc.fetchedAt)

        // 强制刷新被取消：按请求前缓存实际内容恢复 .empty，不回 idle
        await svc.refresh()
        XCTAssertEqual(svc.state, .empty)
        XCTAssertNil(svc.refreshError)
        XCTAssertTrue(svc.hasCachedResponse)  // 保留空池缓存
        XCTAssertNotNil(svc.fetchedAt)
        XCTAssertFalse(svc.showsFullScreenError)
    }

    // MARK: - 取消保留请求前已有 refreshError

    /// 非空池刷新失败产生 banner，再一次强刷被取消：
    /// 状态保持 loaded，pool/fetchedAt/refreshError 均保持，不因取消清错误。
    func testCancellationPreservesRefreshErrorAfterRefreshFailure() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: 1_700_000_000))
        let fetcher = MockFetcher()
        fetcher.steps = [
            .success(try makeResponse(works: [(1, "W1", "[\(rank("day", "voice", "2024-01-10", 1))]")])),
            .failure(transportError()),   // 刷新失败产生 banner
            .failure(CancellationError())  // 再次强刷被取消
        ]
        let svc = makeService(clock: clock, fetcher: fetcher)
        await svc.loadFirst()
        XCTAssertEqual(svc.state, .loaded)
        let poolID = svc.pool?.works.first?.work.id
        let fetchedAt = svc.fetchedAt

        // 刷新失败：保留非空池 + 叠加 refreshError banner
        await svc.refresh()
        XCTAssertEqual(svc.state, .loaded)
        XCTAssertNotNil(svc.refreshError)
        XCTAssertEqual(svc.pool?.works.first?.work.id, poolID)
        XCTAssertEqual(svc.fetchedAt, fetchedAt)
        let banner = svc.refreshError

        // 再次强刷被取消：状态保持 loaded，pool/fetchedAt/refreshError 均保持
        await svc.refresh()
        XCTAssertEqual(svc.state, .loaded)
        XCTAssertEqual(svc.refreshError, banner)  // 保留请求前已有 refreshError
        XCTAssertEqual(svc.pool?.works.first?.work.id, poolID)
        XCTAssertEqual(svc.fetchedAt, fetchedAt)
        XCTAssertFalse(svc.showsFullScreenError)
    }

    /// 空池保护路径产生 refreshError（刷新返回空池但保留非空池），再次强刷被取消：
    /// 状态保持 loaded，pool/fetchedAt/refreshError 均保持。
    func testCancellationPreservesRefreshErrorAfterEmptyPoolProtection() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: 1_700_000_000))
        let fetcher = MockFetcher()
        fetcher.steps = [
            .success(try makeResponse(works: [(1, "W1", "[\(rank("day", "voice", "2024-01-10", 1))]")])),
            .success(emptyResponse()),       // 空池保护：保留旧池 + refreshError
            .failure(CancellationError())   // 再次强刷被取消
        ]
        let svc = makeService(clock: clock, fetcher: fetcher)
        await svc.loadFirst()
        XCTAssertEqual(svc.state, .loaded)
        let poolID = svc.pool?.works.first?.work.id
        let fetchedAt = svc.fetchedAt

        // 刷新返回空池：空池保护路径保留旧池，叠加 refreshError
        await svc.refresh()
        XCTAssertEqual(svc.state, .loaded)
        XCTAssertNotNil(svc.refreshError)
        XCTAssertEqual(svc.pool?.works.first?.work.id, poolID)
        XCTAssertEqual(svc.fetchedAt, fetchedAt)
        let banner = svc.refreshError

        // 再次强刷被取消：状态保持 loaded，pool/fetchedAt/refreshError 均保持
        await svc.refresh()
        XCTAssertEqual(svc.state, .loaded)
        XCTAssertEqual(svc.refreshError, banner)
        XCTAssertEqual(svc.pool?.works.first?.work.id, poolID)
        XCTAssertEqual(svc.fetchedAt, fetchedAt)
        XCTAssertFalse(svc.showsFullScreenError)
    }

    // MARK: - 缓存命中不清 refreshError

    /// 缓存未过期 loadFirst 命中缓存：不清除既有 refreshError，不发请求。
    /// 仅真实成功响应或 reset 才清除 refreshError。
    func testCacheHitDoesNotClearRefreshError() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: 1_700_000_000))
        let fetcher = MockFetcher()
        fetcher.steps = [
            .success(try makeResponse(works: [(1, "W1", "[\(rank("day", "voice", "2024-01-10", 1))]")])),
            .failure(transportError())  // 刷新失败设 refreshError
        ]
        let svc = makeService(clock: clock, fetcher: fetcher)
        await svc.loadFirst()
        await svc.refresh()
        XCTAssertNotNil(svc.refreshError)
        XCTAssertEqual(svc.state, .loaded)

        // 缓存未过期，loadFirst 命中缓存：不应清除 refreshError，不发请求
        XCTAssertFalse(svc.isCacheExpired)
        await svc.loadFirst()
        XCTAssertEqual(fetcher.callCount, 2)
        XCTAssertNotNil(svc.refreshError)
        XCTAssertEqual(svc.state, .loaded)
    }

    // MARK: - 公开接口错误文案

    /// 榜单 requiresAuth:false，401 不应显示“登录已过期”，应使用中性公开服务文案。
    func testUnauthorizedReturnsNeutralMessageNotLoginExpired() async {
        let clock = TestClock(Date(timeIntervalSince1970: 1_700_000_000))
        let fetcher = MockFetcher()
        fetcher.steps = [.failure(AsmrAPIError.unauthorized)]
        let svc = makeService(clock: clock, fetcher: fetcher)
        await svc.loadFirst()
        if case .error(let msg) = svc.state {
            XCTAssertTrue(msg.contains("公开榜单"), "应使用公开榜单中性文案，实际：\(msg)")
            XCTAssertFalse(msg.contains("登录"), "公开榜单 401 不应显示登录过期，实际：\(msg)")
        } else {
            XCTFail("预期 .error，实际 \(svc.state)")
        }
    }

    // MARK: - generation gate：旧响应不覆盖新响应（callCount 同步）

    /// 可控挂起 fetch：发起两次 loadFirst，先完成第二次（新 generation），
    /// 再完成第一次（旧 generation）——旧响应应被丢弃，不覆盖新状态。
    func testStaleResponseDoesNotOverwriteNewer() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: 1_700_000_000))
        let gate = GatedFetcher()
        let resp1 = try makeResponse(works: [(1, "W1", "[\(rank("day", "voice", "2024-01-10", 1))]")])
        let resp2 = try makeResponse(works: [(2, "W2", "[\(rank("day", "voice", "2024-01-10", 1))]")])
        let svc = RankingService(api: AsmrAPI(), now: { clock.current }, fetchRanking: { p, ps, s in
            try await gate.fetch(page: p, pageSize: ps, subtitle: s)
        })

        // 第一次 loadFirst（generation 1，挂起在 fetch）
        async let first: Void = svc.loadFirst(forceRefresh: true)
        try await gate.waitUntilCallCount(atLeast: 1)
        // 第二次 loadFirst（generation 2，挂起在 fetch；旧 generation 1 将被超越）
        async let second: Void = svc.loadFirst(forceRefresh: true)
        try await gate.waitUntilCallCount(atLeast: 2)

        // 先完成第二次（新响应）：state 应反映 resp2
        gate.release(1, .success(resp2))
        await second
        XCTAssertEqual(gate.callCount, 2)
        XCTAssertEqual(svc.state, .loaded)
        XCTAssertEqual(svc.leaderboard.map(\.work.id), [2])

        // 完成第一次（旧响应，generation 已过期）：不应覆盖 resp2
        gate.release(0, .success(resp1))
        await first
        XCTAssertEqual(svc.state, .loaded)
        XCTAssertEqual(svc.leaderboard.map(\.work.id), [2])
        XCTAssertTrue(gate.isDrained)
    }

    /// 旧请求失败也不覆盖新成功状态：第一次失败挂起，第二次成功先返回，第一次失败被丢弃。
    func testStaleErrorDoesNotOverwriteNewerSuccess() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: 1_700_000_000))
        let gate = GatedFetcher()
        let resp2 = try makeResponse(works: [(2, "W2", "[\(rank("day", "voice", "2024-01-10", 1))]")])
        let svc = RankingService(api: AsmrAPI(), now: { clock.current }, fetchRanking: { p, ps, s in
            try await gate.fetch(page: p, pageSize: ps, subtitle: s)
        })

        async let first: Void = svc.loadFirst(forceRefresh: true)
        try await gate.waitUntilCallCount(atLeast: 1)
        async let second: Void = svc.loadFirst(forceRefresh: true)
        try await gate.waitUntilCallCount(atLeast: 2)

        // 第二次先成功
        gate.release(1, .success(resp2))
        await second
        XCTAssertEqual(svc.state, .loaded)
        XCTAssertEqual(svc.leaderboard.map(\.work.id), [2])

        // 第一次后失败（旧 generation）：不切 error
        gate.release(0, .failure(transportError()))
        await first
        XCTAssertEqual(svc.state, .loaded)
        XCTAssertEqual(svc.leaderboard.map(\.work.id), [2])
        XCTAssertFalse(svc.showsFullScreenError)
        XCTAssertTrue(gate.isDrained)
    }

    /// 请求先于 wait 到达时 waitUntilCallCount 立即返回，不死锁。
    func testWaitUntilCallCountReturnsImmediatelyIfAlreadyReached() async throws {
        let gate = GatedFetcher()
        let resp = try makeResponse(works: [(1, "W1", "[\(rank("day", "voice", "2024-01-10", 1))]")])
        let svc = RankingService(api: AsmrAPI(), now: { Date() }, fetchRanking: { p, ps, s in
            try await gate.fetch(page: p, pageSize: ps, subtitle: s)
        })
        async let first: Void = svc.loadFirst(forceRefresh: true)
        // 请求先到或等待先注册，均须正常唤醒。
        try await gate.waitUntilCallCount(atLeast: 1)
        XCTAssertEqual(gate.callCount, 1)
        gate.release(0, .success(resp))
        await first
        XCTAssertEqual(svc.state, .loaded)
        XCTAssertTrue(gate.isDrained)
    }

    // MARK: - reset 清空

    func testResetClearsCache() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: 1_700_000_000))
        let fetcher = MockFetcher()
        fetcher.steps = [.success(try makeResponse(works: [
            (1, "W1", "[\(rank("day", "voice", "2024-01-10", 1))]")
        ]))]
        let svc = makeService(clock: clock, fetcher: fetcher)
        await svc.loadFirst()
        XCTAssertTrue(svc.hasNonEmptyValidPool)

        svc.reset()
        XCTAssertEqual(svc.state, .idle)
        XCTAssertNil(svc.pool)
        XCTAssertFalse(svc.hasCachedResponse)
        XCTAssertFalse(svc.hasNonEmptyValidPool)
        XCTAssertNil(svc.fetchedAt)
        XCTAssertNil(svc.refreshError)
        XCTAssertTrue(svc.leaderboard.isEmpty)
        XCTAssertEqual(svc.selectedTerm, .day)
        // reset 固定回 .voice（生产音声榜）
        XCTAssertEqual(svc.selectedCategory, .voice)
    }

    // MARK: - 官方来源标注

    func testSourceLabelIsAsmrOneOfficial() {
        XCTAssertEqual(RankingService.sourceLabel, "ASMR.ONE 官方排名记录")
    }

    // MARK: - 封面 URL 缓存

    func testCoverURLsBuiltForPoolWorks() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: 1_700_000_000))
        let fetcher = MockFetcher()
        fetcher.steps = [.success(try makeResponse(works: [
            (1, "W1", "[\(rank("day", "voice", "2024-01-10", 1))]"),
            (2, "W2", "[\(rank("day", "voice", "2024-01-10", 2))]")
        ]))]
        let svc = makeService(clock: clock, fetcher: fetcher)
        await svc.loadFirst()
        XCTAssertNotNil(svc.coverURLs[1])
        XCTAssertNotNil(svc.coverURLs[2])
    }

    // MARK: - 固定 voice 默认 / 不漂回 all / 刷新保留旧内容

    /// 生产固定音声榜：loadFirst/refresh 不改变 selectedCategory，始终为 .voice。
    func testLoadAndRefreshDoNotDriftCategoryAwayFromVoice() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: 1_700_000_000))
        let fetcher = MockFetcher()
        fetcher.steps = [
            .success(try makeResponse(works: [(1, "W1", "[\(rank("day", "voice", "2024-01-10", 1))]")])),
            .success(try makeResponse(works: [(2, "W2", "[\(rank("day", "voice", "2024-01-10", 1))]")]))
        ]
        let svc = makeService(clock: clock, fetcher: fetcher)
        XCTAssertEqual(svc.selectedCategory, .voice)
        await svc.loadFirst()
        XCTAssertEqual(svc.selectedCategory, .voice)
        await svc.refresh()
        XCTAssertEqual(svc.selectedCategory, .voice)
    }

    /// 刷新过程中保留旧榜单内容：有非空有效池时强刷走 .refreshing，
    /// 请求在飞期间 pool/leaderboard 仍可读，不闪空。
    /// 用 GatedFetcher 确定性挂起第二次请求，断言 .refreshing 态下旧内容可见。
    func testRefreshRetainsOldContentWhileRefreshing() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: 1_700_000_000))
        let gate = GatedFetcher()
        let resp1 = try makeResponse(works: [(1, "W1", "[\(rank("day", "voice", "2024-01-10", 1))]")])
        let resp2 = try makeResponse(works: [(2, "W2", "[\(rank("day", "voice", "2024-01-10", 1))]")])
        let svc = RankingService(api: AsmrAPI(), now: { clock.current }, fetchRanking: { p, ps, s in
            try await gate.fetch(page: p, pageSize: ps, subtitle: s)
        })

        async let first: Void = svc.loadFirst()
        try await gate.waitUntilCallCount(atLeast: 1)
        gate.release(0, .success(resp1))
        await first
        XCTAssertEqual(svc.state, .loaded)
        XCTAssertEqual(svc.leaderboard.map(\.work.id), [1])

        // 强刷：请求挂起在 gate，期间状态为 .refreshing，旧内容仍可读
        async let refresh: Void = svc.refresh()
        try await gate.waitUntilCallCount(atLeast: 2)
        XCTAssertEqual(svc.state, .refreshing)
        XCTAssertTrue(svc.hasNonEmptyValidPool)
        XCTAssertEqual(svc.leaderboard.map(\.work.id), [1])

        // 释放刷新响应：更新为新池
        gate.release(1, .success(resp2))
        await refresh
        XCTAssertEqual(svc.state, .loaded)
        XCTAssertEqual(svc.leaderboard.map(\.work.id), [2])
        XCTAssertNil(svc.refreshError)
        XCTAssertTrue(gate.isDrained)
    }

    /// 多个并发 waiter 超时必须全部恢复并清空挂起状态。
    func testConcurrentWaitersBothTimeoutAndDrain() async {
        let gate = GatedFetcher()
        // 不发起 fetch，callCount=0；两个并发 wait(atLeast:1) 均不达标，超时后应全部 throw。
        async let w1: Void = gate.waitUntilCallCount(atLeast: 1, timeoutSeconds: 0.3)
        async let w2: Void = gate.waitUntilCallCount(atLeast: 1, timeoutSeconds: 0.3)
        do {
            try await w1
            XCTFail("w1 应超时 throw")
        } catch GatedFetcher.WaitError.timeout {
        } catch {
            XCTFail("w1 意外错误 \(error)")
        }
        do {
            try await w2
            XCTFail("w2 应超时 throw")
        } catch GatedFetcher.WaitError.timeout {
        } catch {
            XCTFail("w2 意外错误 \(error)")
        }
        XCTAssertTrue(gate.isDrained, "超时后应无 pending waiter/continuation")
    }

    // MARK: - 排名记录日期分组（保留全部 work 各自最新，不做全局日期过滤）

    /// 服务层保留各作品最新记录，不做全局日期过滤；按日期降序、组内排名升序返回。
    func testLeaderboardKeepsAllWorksAcrossDatesNotGlobalSnapshot() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: 1_700_000_000))
        let fetcher = MockFetcher()
        // W1 最新 2024-01-15 rank2（另有 01-10 rank5），W2 最新 2024-01-20 rank1。
        fetcher.steps = [.success(try makeResponse(works: [
            (1, "W1", "[\(rank("day", "voice", "2024-01-10", 5)),\(rank("day", "voice", "2024-01-15", 2))]"),
            (2, "W2", "[\(rank("day", "voice", "2024-01-20", 1))]")
        ]))]
        let svc = makeService(clock: clock, fetcher: fetcher)
        await svc.loadFirst()
        XCTAssertEqual(fetcher.callCount, 1)
        let board = svc.leaderboard
        XCTAssertEqual(board.map(\.work.id), [2, 1])
        XCTAssertEqual(board.map(\.rank), [1, 2])
        XCTAssertEqual(board.map(\.rankDate), ["2024-01-20", "2024-01-15"])
    }

    /// 服务层暴露的 pool 应保留最大记录日期和日期分组接口，组内按排名升序。
    func testServicePoolExposesLatestRecordDateAndGroups() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: 1_700_000_000))
        let fetcher = MockFetcher()
        fetcher.steps = [.success(try makeResponse(works: [
            (1, "W1", "[\(rank("day", "voice", "2024-01-10", 1))]"),
            (2, "W2", "[\(rank("day", "voice", "2024-06-28", 20))]")
        ]))]
        let svc = makeService(clock: clock, fetcher: fetcher)
        await svc.loadFirst()
        guard let pool = svc.pool else {
            XCTFail("pool 应非空")
            return
        }
        XCTAssertEqual(pool.latestRecordDate(for: .day, category: .voice), "2024-06-28")
        let groups = pool.groupedLeaderboard(for: .day, category: .voice)
        XCTAssertEqual(groups.count, 2)
        XCTAssertEqual(groups[0].rankDate, "2024-06-28")
        XCTAssertEqual(groups[0].entries[0].rank, 20)
        XCTAssertEqual(groups[1].rankDate, "2024-01-10")
        XCTAssertEqual(groups[1].entries[0].rank, 1)
    }
}
